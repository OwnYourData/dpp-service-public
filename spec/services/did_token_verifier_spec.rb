# frozen_string_literal: true

require "rails_helper"
require "ed25519"
require "jwt/eddsa"

# EN 18239:2026: the bearer token has to be verifiable. Here it is a self-issued
# JWT signed with the document key of the issuer's did:oyd.
#
# DID resolution is stubbed — these examples are about the verification rules,
# not about oydid, and they must run without network or libsodium.
RSpec.describe DidTokenVerifier do
  let(:did)         { "did:oyd:zQmWdUVpUGY8LdE1PVZUwz8gS7iwa1SfsWVoKx8CsDMFGeD" }
  let(:signing_key) { Ed25519::SigningKey.generate }
  let(:audience)    { "https://dpp-service.example" }

  def token(payload_overrides = {}, key: signing_key, algorithm: "EdDSA", header: {})
    now = Time.now.to_i
    payload = { "iss" => did, "sub" => did, "aud" => audience,
                "iat" => now, "exp" => now + 120, "jti" => SecureRandom.hex(8) }
        .merge(payload_overrides).compact
    JWT.encode(payload, key, algorithm, { "kid" => "#{did}#key-doc" }.merge(header))
  end

  # The same token, put together and signed without ruby-jwt. ruby-jwt refuses
  # to encode some claims a client may still send (a String as iat); this is
  # how such a token reaches the verifier.
  def raw_token(payload_overrides = {})
    now = Time.now.to_i
    payload = { "iss" => did, "sub" => did, "aud" => audience,
                "iat" => now, "exp" => now + 120, "jti" => SecureRandom.hex(8) }
        .merge(payload_overrides).compact
    header = { "alg" => "EdDSA", "typ" => "JWT", "kid" => "#{did}#key-doc" }
    b64 = ->(bytes) { Base64.urlsafe_encode64(bytes, padding: false) }
    input = [header, payload].map { |part| b64.(part.to_json) }.join(".")
    "#{input}.#{b64.(signing_key.sign(input))}"
  end

  # The document key as oydid's multi_decode yields it.
  def ed25519_multicodec(key) = described_class::ED25519_PREFIX + key.verify_key.to_bytes
  def p256_multicodec(key)    = described_class::P256_PREFIX + key.public_key.to_octet_string(:uncompressed)

  before do
    allow(described_class).to receive(:audience).and_return(audience)
    allow(described_class).to receive(:resolve_document_key)
      .with(did).and_return(ed25519_multicodec(signing_key))
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
  end

  after { Rails.cache.clear }

  describe "a well-formed token" do
    it "returns the claims" do
      claims = described_class.call(token)
      expect(claims["iss"]).to eq(did)
      expect(claims["aud"]).to eq(audience)
    end
  end

  describe "rejections" do
    it "rejects a tampered signature without raising" do
      # Regression guard: the ed25519 library raises ArgumentError on a
      # malformed signature, not a JWT::DecodeError. Rescuing only the latter
      # would turn a forged token into a 500 instead of a 401.
      expect(described_class.call(token.sub(/\.[^.]+\z/, ".AAAA"))).to be_nil
    end

    it "rejects alg none" do
      unsigned = JWT.encode({ "iss" => did, "aud" => audience,
                              "exp" => Time.now.to_i + 60 }, nil, "none")
      expect(described_class.call(unsigned)).to be_nil
    end

    it "rejects a token signed by a different key" do
      expect(described_class.call(token(key: Ed25519::SigningKey.generate))).to be_nil
    end

    it "rejects a token addressed to another service" do
      expect(described_class.call(token({ "aud" => "https://somewhere.else" }))).to be_nil
    end

    it "rejects an expired token" do
      now = Time.now.to_i
      expect(described_class.call(token({ "iat" => now - 600, "exp" => now - 60 }))).to be_nil
    end

    it "rejects an issuer that is not a DID" do
      expect(described_class.call(token({ "iss" => "https://lumina.example" }))).to be_nil
    end

    it "rejects a sub that does not match iss" do
      expect(described_class.call(token({ "sub" => "did:oyd:zSomeoneElse" }))).to be_nil
    end

    it "rejects a token that lives longer than the allowed maximum" do
      now = Time.now.to_i
      expect(described_class.call(token({ "iat" => now, "exp" => now + described_class::MAX_LIFETIME + 60 })))
        .to be_nil
    end

    it "rejects garbage" do
      expect(described_class.call("not-a-token")).to be_nil
      expect(described_class.call(nil)).to be_nil
    end
  end

  describe "once only" do
    it "accepts a token once and refuses it when it comes again" do
      once = token

      expect(described_class.call(once)).to be_present
      expect(described_class.call(once)).to be_nil
      expect(described_class.call(token)).to be_present
    end

    it "keeps the jti of each issuer apart" do
      other     = "did:oyd:zQmOtherIssuer"
      other_key = Ed25519::SigningKey.generate
      allow(described_class).to receive(:resolve_document_key).with(other).and_return(ed25519_multicodec(other_key))
      now = Time.now.to_i
      foreign = JWT.encode({ "iss" => other, "sub" => other, "aud" => audience, "iat" => now, "exp" => now + 60,
                             "jti" => "shared" }, other_key, "EdDSA", { "kid" => "#{other}#key-doc" })

      expect(described_class.call(token({ "jti" => "shared" }))).to be_present
      expect(described_class.call(foreign)).to be_present
    end

    it "records only the issuer, the jti and the expiry, for as long as the token holds" do
      claims = described_class.call(token({ "jti" => "kept" }))

      use = TokenUse.find_by!(issuer: did, jti: "kept")
      expect(use.expires_at).to eq(claims["exp"])
      expect(TokenUse.column_names).to contain_exactly("id", "issuer", "jti", "expires_at")
    end

    it "does not record a token that fails, so a corrected one with the same jti still goes through" do
      expect(described_class.call(token({ "jti" => "retry", "aud" => "https://somewhere.else" }))).to be_nil

      expect(described_class.call(token({ "jti" => "retry" }))).to be_present
    end

    it "lets go of the record once the token has expired" do
      TokenUse.record!(issuer: did, jti: "old", expires_at: Time.now.to_i - 1)
      TokenUse.prune!

      expect(TokenUse.where(jti: "old")).to be_empty
    end

    it "refuses a token without a jti, or with one that is not a short string" do
      expect(described_class.call(token({ "jti" => nil }))).to be_nil
      expect(described_class.call(token({ "jti" => 42 }))).to be_nil
      expect(described_class.call(token({ "jti" => "x" * 256 }))).to be_nil
    end

    it "refuses a token that expires further out than the longest lifetime, with or without iat" do
      now = Time.now.to_i
      far = now + described_class::MAX_LIFETIME + described_class::CLOCK_SKEW + 10

      expect(described_class.call(token({ "iat" => nil, "exp" => far }))).to be_nil
      expect(described_class.call(token({ "iat" => now - 30, "exp" => now + described_class::MAX_LIFETIME - 30 })))
        .to be_present
    end
  end

  describe "a client clock running ahead" do
    include ActiveSupport::Testing::TimeHelpers

    # Frozen on a whole second, so that "now + 61 s" is exactly 61 s ahead of
    # the clock the verifier reads.
    around { |example| travel_to(Time.utc(2026, 12, 1, 10, 53, 0)) { example.run } }

    let(:now) { Time.now.to_i }

    # The reason of a refusal goes to the log; the examples below check that it
    # is the iat and not some other rule that refused the token.
    before { allow(Rails.logger).to receive(:info).and_call_original }

    it "accepts an iat one second ahead" do
      expect(described_class.call(token({ "iat" => now + 1 }))).to be_present
    end

    it "accepts an iat just inside the tolerance" do
      expect(described_class.call(token({ "iat" => now + 59 }))).to be_present
    end

    it "refuses an iat beyond the tolerance" do
      expect(Rails.logger).to receive(:info).with(/JWT::InvalidIatError/)
      expect(described_class.call(token({ "iat" => now + described_class::CLOCK_SKEW + 1 }))).to be_nil
    end

    it "refuses an iat that is not a number" do
      expect(Rails.logger).to receive(:info).with(/JWT::InvalidIatError/)
      expect(described_class.call(raw_token({ "iat" => now.to_s }))).to be_nil
    end

    it "still accepts a token without iat" do
      expect(described_class.call(token({ "iat" => nil }))).to be_present
    end
  end

  describe "resolution cache" do
    it "resolves a DID once and serves further tokens from the cache" do
      3.times { described_class.call(token) }
      expect(described_class).to have_received(:resolve_document_key).once
    end

    it "caches a failed resolution too, so unknown DIDs cannot drive lookups" do
      unknown = "did:oyd:zUnknown"
      allow(described_class).to receive(:resolve_document_key).with(unknown).and_return(nil)

      3.times do
        described_class.call(JWT.encode({ "iss" => unknown, "aud" => audience,
                                          "iat" => Time.now.to_i,
                                          "exp" => Time.now.to_i + 60 },
                                        signing_key, "EdDSA"))
      end
      expect(described_class).to have_received(:resolve_document_key).with(unknown).once
    end
  end

  # A document key on P-256, as a secure element or an HSM holds it. The token
  # is then signed with ES256: r || s over BASE64URL(header) "." BASE64URL(payload).
  describe "a P-256 document key" do
    include ActiveSupport::Testing::TimeHelpers

    around { |example| travel_to(Time.utc(2026, 12, 1, 18, 0, 0)) { example.run } }

    let(:p256_did) { "did:oyd:zQmP256DocumentKeyHolder" }
    let(:p256_key) { OpenSSL::PKey::EC.generate("prime256v1") }
    let(:now)      { Time.now.to_i }

    def p256_claims(overrides = {})
      { "iss" => p256_did, "sub" => p256_did, "aud" => audience,
        "iat" => now, "exp" => now + 120, "jti" => SecureRandom.hex(8) }.merge(overrides).compact
    end

    def es256_token(overrides = {}, key: p256_key)
      JWT.encode(p256_claims(overrides), key, "ES256", { "kid" => "#{p256_did}#key-doc", "typ" => "JWT" })
    end

    # Put together by hand: the signing input, and a signature of the caller's
    # choice over it.
    def hand_made(header, payload)
      b64 = ->(bytes) { Base64.urlsafe_encode64(bytes, padding: false) }
      input = [header, payload].map { |part| b64.(part.to_json) }.join(".")
      [input, ->(signature) { "#{input}.#{b64.(signature)}" }]
    end

    before do
      allow(described_class).to receive(:resolve_document_key).with(p256_did).and_return(p256_multicodec(p256_key))
      allow(Rails.logger).to receive(:info).and_call_original
    end

    it "accepts an ES256 token" do
      claims = described_class.call(es256_token)

      expect(claims).to include("iss" => p256_did, "aud" => audience)
    end

    it "accepts an ES256 token that binds a write in its rqh, and hands the claim on" do
      rqh = RequestBinding.digest("POST", "/dpp/v1/dpps", '{"granularity":"item"}')

      expect(described_class.call(es256_token({ "rqh" => rqh }))).to include("rqh" => rqh)
    end

    it "accepts an ES256 token signed by hand, r || s over header and payload" do
      input, assemble = hand_made({ "alg" => "ES256", "typ" => "JWT", "kid" => "#{p256_did}#key-doc" }, p256_claims)
      der = p256_key.sign(OpenSSL::Digest.new("SHA256"), input)
      r_and_s = OpenSSL::ASN1.decode(der).value.map { |n| n.value.to_s(2).rjust(32, "\x00".b) }.join

      expect(described_class.call(assemble.(r_and_s))).to be_present
    end

    it "accepts it once only, like any token" do
      once = es256_token

      expect(described_class.call(once)).to be_present
      expect(described_class.call(once)).to be_nil
    end

    it "refuses EdDSA for a P-256 document key" do
      expect(Rails.logger).to receive(:info).with(/IncorrectAlgorithm.*does not match the P-256 document key/)
      eddsa = JWT.encode(p256_claims, Ed25519::SigningKey.generate, "EdDSA", { "kid" => "#{p256_did}#key-doc" })

      expect(described_class.call(eddsa)).to be_nil
    end

    it "refuses ES256 for an Ed25519 document key" do
      expect(Rails.logger).to receive(:info).with(/IncorrectAlgorithm.*does not match the Ed25519 document key/)
      es256 = JWT.encode(p256_claims("iss" => did, "sub" => did), p256_key, "ES256", { "kid" => "#{did}#key-doc" })

      expect(described_class.call(es256)).to be_nil
    end

    it "refuses a tampered signature" do
      token = es256_token
      signature = Base64.urlsafe_decode64(token.split(".").last + "==")
      flipped = signature.dup.tap { |s| s.setbyte(10, s.getbyte(10) ^ 0x01) }
      tampered = token.sub(/\.[^.]+\z/, ".#{Base64.urlsafe_encode64(flipped, padding: false)}")

      expect(described_class.call(tampered)).to be_nil
    end

    it "refuses a token signed by another P-256 key" do
      expect(described_class.call(es256_token(key: OpenSSL::PKey::EC.generate("prime256v1")))).to be_nil
    end

    it "refuses a DER-encoded signature in place of r || s" do
      input, assemble = hand_made({ "alg" => "ES256", "typ" => "JWT", "kid" => "#{p256_did}#key-doc" }, p256_claims)
      der = p256_key.sign(OpenSSL::Digest.new("SHA256"), input)

      expect(Rails.logger).to receive(:info).with(/ES256 signature has #{der.bytesize} bytes.*DER is not accepted/)
      expect(described_class.call(assemble.(der))).to be_nil
    end

    it "refuses ES384, HS256 and none for a P-256 document key" do
      es384 = JWT.encode(p256_claims, OpenSSL::PKey::EC.generate("secp384r1"), "ES384")
      hs256 = JWT.encode(p256_claims, "shared secret", "HS256")
      none  = JWT.encode(p256_claims, nil, "none")

      [es384, hs256, none].each do |token|
        expect(described_class.call(token)).to be_nil
      end
      expect(Rails.logger).to have_received(:info).with(/IncorrectAlgorithm.*is not accepted/).exactly(3).times
    end

    it "still checks aud, exp and the lifetime" do
      expect(described_class.call(es256_token({ "aud" => "https://somewhere.else" }))).to be_nil
      expect(described_class.call(es256_token({ "iat" => now - 600, "exp" => now - 60 }))).to be_nil
      expect(described_class.call(es256_token({ "exp" => now + described_class::MAX_LIFETIME + 120 }))).to be_nil
      expect(described_class.call(es256_token({ "iat" => now + described_class::CLOCK_SKEW + 1 }))).to be_nil
    end

    it "refuses a document key of a type it does not verify, and says so" do
      other_did = "did:oyd:zQmSecp256k1Holder"
      allow(described_class).to receive(:resolve_document_key).with(other_did).and_return("\xE7\x01".b + ("\x02".b * 33))
      expect(Rails.logger).to receive(:info).with(/document key of #{other_did} is unsupported codec 0xe701/)
      token = JWT.encode(p256_claims("iss" => other_did, "sub" => other_did), p256_key, "ES256")

      expect(described_class.call(token)).to be_nil
    end

    it "refuses a P-256 key that is not a point on the curve" do
      broken = "did:oyd:zQmBrokenPoint"
      allow(described_class).to receive(:resolve_document_key).with(broken)
        .and_return(described_class::P256_PREFIX + "\x04".b + ("\x01".b * 64))
      token = JWT.encode(p256_claims("iss" => broken, "sub" => broken), p256_key, "ES256")

      expect(described_class.call(token)).to be_nil
    end

    it "accepts a compressed P-256 point in the DID document too" do
      compressed = described_class::P256_PREFIX + p256_key.public_key.to_octet_string(:compressed)
      allow(described_class).to receive(:resolve_document_key).with(p256_did).and_return(compressed)

      expect(described_class.call(es256_token)).to be_present
    end

    it "resolves the DID once for tokens and delegation alike" do
      described_class.call(es256_token)
      described_class.public_key_for(p256_did)
      described_class.call(es256_token)

      expect(described_class).to have_received(:resolve_document_key).with(p256_did).once
    end
  end

  # docs/Delegation.md §8 rule 2: the delegation is EdDSA, and public_key_for
  # hands out an Ed25519 key or nothing.
  describe ".public_key_for" do
    it "returns the Ed25519 key of an Ed25519 DID" do
      expect(described_class.public_key_for(did).to_bytes).to eq(signing_key.verify_key.to_bytes)
    end

    it "returns nil for a DID whose document key is P-256" do
      p256 = "did:oyd:zQmP256Delegator"
      allow(described_class).to receive(:resolve_document_key)
        .with(p256).and_return(p256_multicodec(OpenSSL::PKey::EC.generate("prime256v1")))

      expect(described_class.public_key_for(p256)).to be_nil
      expect(described_class.document_key_for(p256).type).to eq(described_class::P256)
    end

    it "reads an Ed25519 key written with the length byte of oydid before 0.5.6" do
      legacy = "legacy-did"
      allow(described_class).to receive(:resolve_document_key)
        .with(legacy).and_return("\xED\x20".b + signing_key.verify_key.to_bytes)

      expect(described_class.public_key_for(legacy).to_bytes).to eq(signing_key.verify_key.to_bytes)
    end
  end

  describe ".enabled?" do
    it "is off unless DPP_AUTH_MODE says otherwise" do
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with("DPP_AUTH_MODE", "permissive").and_return("permissive")
      expect(described_class).not_to be_enabled
    end

    it "is on for did" do
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with("DPP_AUTH_MODE", "permissive").and_return("did")
      expect(described_class).to be_enabled
    end
  end
end
