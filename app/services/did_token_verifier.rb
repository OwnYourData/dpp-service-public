# frozen_string_literal: true

require "jwt"
require "ed25519"
# Registers the EdDSA algorithm with the jwt gem. Without it every EdDSA token
# is refused with "Unsupported signing method" — the gem ships algorithms
# separately and oydid, which pulls jwt-eddsa in, is loaded lazily.
require "jwt/eddsa"
require "openssl"
require "timeout"

# Verifies self-issued bearer tokens against the DID of their issuer
# (EN 18239:2026, on the identifier basis of EN 18219:2026).
#
# The economic operator signs a short-lived JWT with the document key of its own
# did:oyd. This service resolves the DID, takes the public key out of the DID
# document and verifies the signature — no central identity provider, and a
# revoked DID stops working on its own.
#
# Expected token:
#
#   Header   { "alg": "EdDSA" | "ES256", "kid": "<did>#key-doc", "typ": "JWT" }
#   Payload  { "iss": "<did>", "sub": "<did>",
#              "aud": "<public base URL of this service>",
#              "iat": …, "exp": … , "jti": … }
#
# +aud+ is what keeps a token issued for a different service from being replayed
# here. Within this service a token is accepted once: its +jti+ is recorded for
# its lifetime (TokenUse), in the database every replica shares, and the same
# +jti+ of the same issuer is refused after that. A client mints a token per
# request. The lifetime is bounded from now as well as from +iat+, so that no
# record has to be kept longer than MAX_LIFETIME.
#
# The algorithm follows from the type of the document key, and only from it:
# an Ed25519 key signs with EdDSA, a P-256 key with ES256 (RFC 7518 3.4, the
# signature being r || s, 64 bytes). A P-256 key is what a secure element or an
# HSM typically holds. Any other pairing, and any other algorithm, is refused.
class DidTokenVerifier
  # The type of the document key, and the algorithm that goes with it, come
  # from DidDocumentKey; bin/verify_writes uses the same place.
  ED25519               = DidDocumentKey::ED25519
  P256                  = DidDocumentKey::P256
  ALGORITHMS            = DidDocumentKey::ALGORITHMS
  ES256_SIGNATURE_BYTES = DidDocumentKey::ES256_SIGNATURE_BYTES
  DocumentKey           = DidDocumentKey::Key

  # Resolving a did:oyd goes over the network and takes ~1–2 s. Verifying every
  # request that way is not viable, and an attacker could force unbounded
  # outbound lookups with invented DIDs. Both are handled by caching the public
  # key — and by caching failures too, which is what bounds the abuse.
  #
  # The positive TTL is also the window in which a revoked DID is still
  # accepted. Shorten it if that matters more than latency.
  CACHE_TTL          = ENV.fetch("DID_AUTH_CACHE_TTL", 300).to_i
  NEGATIVE_CACHE_TTL = ENV.fetch("DID_AUTH_NEGATIVE_CACHE_TTL", 60).to_i
  RESOLVE_TIMEOUT    = ENV.fetch("DID_AUTH_RESOLVE_TIMEOUT", 10).to_i

  # Tokens are meant to be short-lived. A long-lived one is not necessarily
  # forged, but it defeats the point of not having revocation, so it is refused.
  MAX_LIFETIME = ENV.fetch("DID_AUTH_MAX_LIFETIME", 900).to_i

  # Tolerance for a client whose clock runs ahead of this service's, in
  # seconds. It applies to both time bounds a token has to meet: +iat+ may lie
  # up to CLOCK_SKEW in the future, and +exp+ up to MAX_LIFETIME + CLOCK_SKEW.
  # Without it, a client that rounds +iat+ up, or whose clock is a fraction of
  # a second ahead, would be refused at random.
  CLOCK_SKEW = 60

  UNRESOLVABLE = "unresolvable"

  ED25519_PREFIX = DidDocumentKey::ED25519_PREFIX
  P256_PREFIX    = DidDocumentKey::P256_PREFIX

  class << self
    # "did" turns verification and owner binding on. Anything else keeps the
    # previous behaviour, where the token is decoded but not verified.
    def mode
      ENV.fetch("DPP_AUTH_MODE", "permissive")
    end

    def enabled?
      mode == "did"
    end

    # The value a token's +aud+ has to carry. Defaults to this service's public
    # base URL, which is what a client can discover.
    def audience
      ENV.fetch("DPP_AUTH_AUDIENCE", DidOyd.endpoint_base)
    end

    # Returns the verified claims, or nil if the token is not acceptable.
    # Never raises: every failure is an authentication failure.
    def call(token)
      claims = verify!(token)
      claims
    rescue StandardError => e
      # Deliberately StandardError, not JWT::DecodeError: a tampered signature
      # surfaces as ArgumentError from the ed25519 library, and that would
      # otherwise become a 500 instead of a 401.
      Rails.logger.info("[did-auth] rejected: #{e.class}: #{e.message}")
      nil
    end

    # Ed25519 public key of the DID's document key, from cache or the VDR, or
    # nil — also when the document key is of another type.
    #
    # Public because the delegation model (docs/Delegation.md §8 rule 2) needs
    # exactly this and nothing else from here: resolve a DID, cache the answer,
    # hand back a key. Sharing it keeps one resolution cache and one revocation
    # window in the service instead of two that drift apart. The delegation is
    # signed with EdDSA only, so a DID whose document key is P-256 yields nil
    # here rather than a key that cannot be right.
    def public_key_for(did)
      document_key = document_key_for(did)
      document_key&.type == ED25519 ? document_key.key : nil
    end

    # The DID's document key with its type (DocumentKey), from cache or the
    # VDR, or nil when the DID cannot be resolved.
    #
    # Written explicitly rather than through Rails.cache.fetch, because hits and
    # misses need different lifetimes: a failure is cached only briefly (that is
    # what bounds abuse without pinning a temporary outage for minutes), a key
    # for as long as we are willing to miss a revocation.
    def document_key_for(did)
      cache_key = "did-auth/document-key/#{did}"
      cached = Rails.cache.read(cache_key)

      if cached.nil?
        typed = classify(resolve_document_key(did), did)
        if typed
          Rails.cache.write(cache_key, typed, expires_in: CACHE_TTL)
          cached = typed
        else
          Rails.cache.write(cache_key, UNRESOLVABLE, expires_in: NEGATIVE_CACHE_TTL)
          cached = UNRESOLVABLE
        end
      end
      return nil if cached == UNRESOLVABLE

      build_document_key(*cached)
    end

    private

    def verify!(token)
      unverified_payload, header = JWT.decode(token.to_s, nil, false)

      algorithm = header["alg"]
      unless ALGORITHMS.value?(algorithm)
        raise JWT::IncorrectAlgorithm, "alg #{algorithm.inspect} is not accepted (#{ALGORITHMS.values.join(', ')})"
      end

      issuer = unverified_payload["iss"].to_s
      raise JWT::InvalidIssuerError, "iss is not a DID" unless issuer.start_with?("did:")

      document_key = document_key_for(issuer)
      raise JWT::VerificationError, "cannot resolve #{issuer}" if document_key.nil?
      unless document_key.supported?
        raise JWT::VerificationError, "document key of #{issuer} is #{document_key.type}, which is not supported"
      end
      if algorithm != document_key.algorithm
        raise JWT::IncorrectAlgorithm,
              "alg #{algorithm} does not match the #{document_key.type} document key of #{issuer} " \
              "(expected #{document_key.algorithm})"
      end
      verify_es256_signature_form!(token) if algorithm == ALGORITHMS[P256]

      claims, = JWT.decode(token.to_s, document_key.key, true,
                           algorithm:          algorithm,
                           aud:                audience,
                           verify_aud:         true,
                           verify_expiration:  true,
                           verify_iat:         false,
                           required_claims:    %w[iss aud exp jti])
      verify_iat!(claims)

      lifetime = claims["exp"].to_i - claims["iat"].to_i
      if claims["iat"] && lifetime > MAX_LIFETIME
        raise JWT::InvalidPayload, "token lifetime #{lifetime}s exceeds #{MAX_LIFETIME}s"
      end
      if claims["exp"].to_i > Time.now.to_i + MAX_LIFETIME + CLOCK_SKEW
        raise JWT::InvalidPayload, "token expires more than #{MAX_LIFETIME}s from now"
      end
      if claims["sub"].present? && claims["sub"] != issuer
        raise JWT::InvalidSubError, "sub does not match iss (token is not self-issued)"
      end
      jti = claims["jti"]
      unless jti.is_a?(String) && jti.present? && jti.length <= TokenUse::MAX_JTI
        raise JWT::InvalidJtiError, "jti must be a string of at most #{TokenUse::MAX_JTI} characters"
      end

      TokenUse.record!(issuer: issuer, jti: jti, expires_at: claims["exp"].to_i)
      claims
    end

    # ruby-jwt checks +iat+ against the current time without any leeway, so
    # this is done here instead: +iat+ is optional, has to be a number when
    # present, and may lie at most CLOCK_SKEW seconds ahead of this clock.
    def verify_iat!(claims)
      return unless claims.key?("iat")

      iat = claims["iat"]
      raise JWT::InvalidIatError, "Invalid iat: not a number" unless iat.is_a?(Numeric)
      return if iat <= Time.now.to_f + CLOCK_SKEW

      raise JWT::InvalidIatError, "Invalid iat: more than #{CLOCK_SKEW}s in the future"
    end

    # A JWS carries an ES256 signature as r || s (RFC 7518 3.4). A DER-encoded
    # ECDSA signature, as an HSM or OpenSSL hands it out, is not a valid JWS
    # signature; it is refused with that reason rather than failing somewhere
    # in the conversion.
    def verify_es256_signature_form!(token)
      encoded = token.to_s.split(".")[2].to_s
      signature = Base64.urlsafe_decode64(encoded + ("=" * ((4 - (encoded.length % 4)) % 4)))
      return if signature.bytesize == ES256_SIGNATURE_BYTES

      raise JWT::VerificationError,
            "ES256 signature has #{signature.bytesize} bytes, expected r || s of #{ES256_SIGNATURE_BYTES} (DER is not accepted)"
    end

    # The cacheable [type, bytes] pair of the document key (DidDocumentKey),
    # or nil when there is none or it is not a valid key.
    def classify(raw, did)
      DidDocumentKey.classify(raw)
    rescue DidDocumentKey::Invalid => e
      Rails.logger.info("[did-auth] document key of #{did} is #{e.message}")
      nil
    end

    def build_document_key(type, bytes) = DidDocumentKey.build(type, bytes)

    # Returns the document key as multi_decode yields it (multicodec prefix
    # followed by the key), or nil. The DID document holds
    # "<document key>:<revocation key>"; only the document key signs.
    def resolve_document_key(did)
      require "oydid"

      info = Timeout.timeout(RESOLVE_TIMEOUT) { Oydid.read(did, {}).first }
      return nil if info.nil? || info["error"].to_i != 0

      # The "key" field is positional: slot 0 is the document key (which
      # signs), slot 1 the revocation key. Index explicitly — a further slot
      # would otherwise be picked up silently.
      multibase = info.dig("doc", "key").to_s.split(":")[0]
      return nil if multibase.blank?

      Oydid.multi_decode(multibase).first
    rescue StandardError => e
      Rails.logger.info("[did-auth] cannot resolve #{did}: #{e.class}: #{e.message}")
      nil
    end
  end
end
