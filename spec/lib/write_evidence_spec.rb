# frozen_string_literal: true

require "rails_helper"

# bin/verify_writes: what the owner checks in an export of the write log, with
# nothing but the entries and the keys of the DIDs that signed the tokens.
RSpec.describe WriteEvidence do
  include ActiveSupport::Testing::TimeHelpers

  around { |example| travel_to(Time.utc(2026, 12, 2, 12)) { example.run } }

  let(:owner)    { "did:oyd:zQmEvidenceOwner" }
  let(:key)      { Ed25519::SigningKey.new(Digest::SHA256.digest("evidence/owner")) }
  let(:other)    { Ed25519::SigningKey.new(Digest::SHA256.digest("evidence/other")) }
  let(:p256)     { "did:oyd:zQmEvidenceP256Owner" }
  let(:p256_key) { OpenSSL::PKey::EC.generate("prime256v1") }
  let(:keys) do
    { "#{owner}#key-doc" => DidDocumentKey.build(DidDocumentKey::ED25519, key.verify_key.to_bytes),
      "#{p256}#key-doc" => DidDocumentKey.build(DidDocumentKey::P256,
                                                p256_key.public_key.to_octet_string(:uncompressed)) }
  end
  let(:resolve) { ->(kid) { keys[kid] } }
  let(:now) { Time.now.utc }

  def b64(bytes) = Base64.urlsafe_encode64(bytes, padding: false)

  # r || s, as a JWS carries an ES256 signature.
  def es256(ec_key, input)
    OpenSSL::ASN1.decode(ec_key.sign(OpenSSL::Digest.new("SHA256"), input))
                 .value.map { |n| n.value.to_s(2).rjust(32, "\x00".b) }.join
  end

  # The signature +signer+ makes over +input+: an Ed25519 key signs EdDSA, a
  # P-256 key ES256 (r || s), and :der the same as DER.
  def signature(signer, input, der: false)
    return signer.sign(input) if signer.is_a?(Ed25519::SigningKey)

    der ? signer.sign(OpenSSL::Digest.new("SHA256"), input) : es256(signer, input)
  end

  def token(claims, as: owner, signing_key: key, alg: nil, der: false)
    alg ||= signing_key.is_a?(Ed25519::SigningKey) ? "EdDSA" : "ES256"
    head = b64(JSON.generate({ "alg" => alg, "typ" => "JWT", "kid" => "#{as}#key-doc" }))
    body = b64(JSON.generate(claims))
    "#{head}.#{body}.#{b64(signature(signing_key, "#{head}.#{body}", der: der))}"
  end

  # One write as the export has it: request and outcome.
  def write(n, version:, body: "{\"n\":#{n}}", target: "/dpp/v1/dpps/x", bind: true, signing_key: key, jti: "j#{n}",
            status: 200, at: now + n, as: owner, alg: nil, der: false, method: "PATCH", operation: "UpdateDPPById")
    rqh = RequestBinding.digest(method, target, body)
    claims = { "iss" => as, "sub" => as, "iat" => at.to_i - 5, "exp" => at.to_i + 300, "jti" => jti }
    claims["rqh"] = rqh if bind
    [{ "phase" => "request", "requestId" => "r#{n}", "at" => at.iso8601(6), "operation" => operation,
       "issuer" => as, "jti" => jti, "token" => token(claims, as: as, signing_key: signing_key, alg: alg, der: der),
       "rqh" => (rqh if bind), "method" => method, "target" => target,
       "bodyDigest" => RequestBinding.body_digest(body) }.compact,
     { "phase" => "outcome", "requestId" => "r#{n}", "at" => (at + 1).iso8601(6), "status" => status,
       "version" => version }]
  end

  # A write of the P-256 owner, signed with ES256 unless said otherwise.
  def p256_write(n, version:, **options) = write(n, version: version, as: p256, signing_key: p256_key, **options)

  def check(entries) = described_class.new(entries.flatten, resolve: resolve).check
  def texts(evidence) = evidence.findings.map(&:text)

  it "verifies bound writes whose versions follow one another" do
    evidence = check([write(1, version: 2), write(2, version: 3)])

    expect(evidence).not_to be_failed
    expect(evidence.count(:bound)).to eq(2)
  end

  it "lists a write taken without a request hash as open, not as failed" do
    evidence = check([write(1, version: 2, bind: false)])

    expect(evidence).not_to be_failed
    expect(evidence.count(:unbound)).to eq(1)
  end

  it "fails a token that does not verify with the key of its issuer" do
    evidence = check([write(1, version: 2, signing_key: other)])

    expect(evidence).to be_failed
    expect(texts(evidence)).to include("the token does not verify with the key of #{owner}: the signature is not valid")
  end

  it "fails a recorded body digest the token does not bind" do
    request, outcome = write(1, version: 2)
    request["bodyDigest"] = RequestBinding.body_digest("{\"n\":99}")

    evidence = check([request, outcome])

    expect(evidence).to be_failed
    expect(texts(evidence)).to include("the rqh does not match the method, target and body recorded")
  end

  it "fails a jti that comes twice, a write without outcome, and a version without a write" do
    expect(check([write(1, version: 2), write(2, version: 3, jti: "j1")])).to be_failed
    expect(check([write(1, version: 2).first])).to be_failed
    expect(texts(check([write(1, version: 2), write(2, version: 4)]))).to include("version 3 has no recorded write")
  end

  it "fails a write outside the lifetime of its token" do
    request, outcome = write(1, version: 2)
    request["at"] = (now + 3600).iso8601(6)

    expect(check([request, outcome])).to be_failed
  end

  it "fails a token whose key cannot be resolved, and says so" do
    evidence = check([write(1, version: 2, as: "did:oyd:zQmUnknown")])

    expect(texts(evidence)).to include("the key did:oyd:zQmUnknown#key-doc cannot be resolved")
  end

  # An owner whose document key is P-256, held for instance in a secure
  # element: its tokens are ES256, the signature r || s.
  describe "writes of a P-256 owner" do
    it "verifies an export of ES256 writes: create and two changes" do
      evidence = check([p256_write(1, version: 1, method: "POST", target: "/dpp/v1/dpps", operation: "CreateDPP"),
                        p256_write(2, version: 2), p256_write(3, version: 3)])

      expect(evidence).not_to be_failed
      expect(evidence.count(:bound)).to eq(3)
    end

    it "verifies a mixed export of an Ed25519 and a P-256 owner" do
      evidence = check([write(1, version: 2), p256_write(2, version: 3), write(3, version: 4),
                        p256_write(4, version: 5)])

      expect(evidence).not_to be_failed
      expect(evidence.count(:bound)).to eq(4)
    end

    it "fails an ES256 token against an Ed25519 key" do
      p256_signed_for_ed25519 = write(1, version: 2, signing_key: p256_key)

      expect(texts(check([p256_signed_for_ed25519])))
        .to include("the token does not verify with the key of #{owner}: " \
                    'alg "ES256" does not match the Ed25519 key (expected EdDSA)')
    end

    it "fails an EdDSA token against a P-256 key" do
      ed25519_signed_for_p256 = p256_write(1, version: 2, signing_key: key)

      expect(texts(check([ed25519_signed_for_p256])))
        .to include("the token does not verify with the key of #{p256}: " \
                    'alg "EdDSA" does not match the P-256 key (expected ES256)')
    end

    it "fails a DER-encoded signature in place of r || s" do
      evidence = check([p256_write(1, version: 2, der: true)])

      expect(evidence).to be_failed
      expect(texts(evidence).join).to match(/ES256 signature has \d+ bytes, expected r \|\| s of 64 \(DER is not accepted\)/)
    end

    it "fails a tampered ES256 signature" do
      request, outcome = p256_write(1, version: 2)
      head, body, sig = request["token"].split(".")
      raw = Base64.urlsafe_decode64(sig + "=" * (-sig.length % 4))
      raw.setbyte(40, raw.getbyte(40) ^ 0x01)
      request["token"] = "#{head}.#{body}.#{b64(raw)}"

      expect(texts(check([request, outcome])))
        .to include("the token does not verify with the key of #{p256}: the signature is not valid")
    end

    it "fails a changed body the rqh of an ES256 token does not bind" do
      request, outcome = p256_write(1, version: 2)
      request["bodyDigest"] = RequestBinding.body_digest("{\"n\":99}")

      evidence = check([request, outcome])

      expect(evidence).to be_failed
      expect(texts(evidence)).to eq(["the rqh does not match the method, target and body recorded"])
    end

    it "fails a key of a type it does not verify" do
      keys["#{p256}#key-doc"] = DidDocumentKey.build("unsupported codec 0xe701", nil)

      expect(texts(check([p256_write(1, version: 2)])))
        .to include("the token does not verify with the key of #{p256}: the key is unsupported codec 0xe701, " \
                    "which is not supported")
    end
  end
end
