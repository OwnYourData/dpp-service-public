# frozen_string_literal: true

require "ed25519"
require "openssl"

# The document key of a did:oyd: what type it is, the key object to verify
# with, and the one JWS algorithm a signature made with it may name.
#
# Plain Ruby, no Rails: the service verifies bearer tokens with it
# (DidTokenVerifier), and bin/verify_writes checks the tokens of a write log
# outside the application (WriteEvidence). One place for both, so a token the
# service took is one the owner's check takes.
#
# The algorithm follows from the type of the key, and only from it: an Ed25519
# key signs with EdDSA (RFC 8037), a P-256 key with ES256 (RFC 7518 3.4), whose
# signature in a JWS is r || s, 64 bytes. A DER-encoded ECDSA signature is not
# a JWS signature and is refused.
module DidDocumentKey
  ED25519 = "Ed25519"
  P256    = "P-256"

  # Key type => the one algorithm a signature made with it may name.
  ALGORITHMS = { ED25519 => "EdDSA", P256 => "ES256" }.freeze

  # Length of an ES256 signature in a JWS: r and s, 32 bytes each.
  ES256_SIGNATURE_BYTES = 64

  # Multicodec prefixes of the document key as oydid writes it (multi_decode
  # output): ed25519-pub (0xed) followed by 32 key bytes, and p256-pub (0x1200,
  # varint 0x80 0x24) followed by the point, uncompressed (65 bytes) or
  # compressed (33 bytes).
  ED25519_PREFIX = "\xED\x01".b
  P256_PREFIX    = "\x80\x24".b

  # A P-256 key that is not a point on the curve.
  class Invalid < StandardError; end

  # +key+ is an Ed25519::VerifyKey or an OpenSSL::PKey::EC; it is nil when the
  # type is not one this service verifies (+type+ then names the codec found).
  Key = Struct.new(:type, :key) do
    def supported? = !key.nil?
    def algorithm  = ALGORITHMS[type]

    # Why +signature+ over +signing_input+, made with +algorithm+, is not
    # acceptable for this key, or nil when it is.
    def refusal(algorithm, signing_input, signature)
      return "the key is #{type}, which is not supported" unless supported?
      return "alg #{algorithm.inspect} does not match the #{type} key (expected #{self.algorithm})" if algorithm != self.algorithm

      if type == P256 && signature.bytesize != ES256_SIGNATURE_BYTES
        return "the ES256 signature has #{signature.bytesize} bytes, expected r || s of " \
               "#{ES256_SIGNATURE_BYTES} (DER is not accepted)"
      end
      return "the signature is not valid" unless verifies?(signing_input, signature)

      nil
    end

    private

    def verifies?(signing_input, signature)
      case type
      when ED25519
        key.verify(signature, signing_input)
        true
      when P256
        r, s = signature.unpack("a32a32").map { |half| OpenSSL::BN.new(half, 2) }
        der = OpenSSL::ASN1::Sequence([OpenSSL::ASN1::Integer(r), OpenSSL::ASN1::Integer(s)]).to_der
        key.verify(OpenSSL::Digest.new("SHA256"), der, signing_input)
      else
        false
      end
    rescue Ed25519::VerifyError, OpenSSL::PKey::PKeyError, ArgumentError
      false
    end
  end

  module_function

  # The multicodec-prefixed document key (what Oydid.multi_decode yields) as a
  # cacheable [type, bytes] pair: the 32 key bytes for Ed25519, the
  # uncompressed point for P-256, or ["unsupported codec 0x…", nil] for a key
  # of another type. nil when there is no key. Raises Invalid for a P-256 key
  # that is not a point on the curve.
  #
  # The Ed25519 branch mirrors oydid: 34 bytes starting with 0xed, the key in
  # the last 32 (oydid before 0.5.6 wrote a length byte where the varint
  # continuation now is).
  def classify(raw)
    return nil if raw.nil?

    raw = raw.b
    if raw.bytesize == 34 && raw.getbyte(0) == ED25519_PREFIX.getbyte(0)
      [ED25519, raw[-32..]]
    elsif raw.start_with?(P256_PREFIX)
      point = OpenSSL::PKey::EC::Point.new(p256_group, OpenSSL::BN.new(raw[2..], 2))
      [P256, point.to_octet_string(:uncompressed)]
    else
      ["unsupported codec 0x#{raw[0, 2].unpack1('H*')}", nil]
    end
  rescue OpenSSL::PKey::EC::Point::Error, OpenSSL::BNError => e
    raise Invalid, "not a P-256 point: #{e.class}: #{e.message}"
  end

  # The Key for a pair from classify.
  def build(type, bytes)
    case type
    when ED25519 then Key.new(type, Ed25519::VerifyKey.new(bytes))
    when P256    then Key.new(type, p256_public_key(bytes))
    else              Key.new(type, nil)
    end
  end

  # The Key for a multicodec-prefixed document key, or nil when there is none
  # or it is not a valid key.
  def from_multicodec(raw)
    typed = classify(raw)
    typed && build(*typed)
  rescue Invalid
    nil
  end

  # An OpenSSL public key for an uncompressed P-256 point. OpenSSL 3 keys
  # cannot be assembled in place, so it goes through SubjectPublicKeyInfo.
  def p256_public_key(point)
    spki = OpenSSL::ASN1::Sequence([
      OpenSSL::ASN1::Sequence([OpenSSL::ASN1::ObjectId("id-ecPublicKey"), OpenSSL::ASN1::ObjectId("prime256v1")]),
      OpenSSL::ASN1::BitString(point)
    ])
    OpenSSL::PKey::EC.new(spki.to_der)
  end

  def p256_group = OpenSSL::PKey::EC::Group.new("prime256v1")
end
