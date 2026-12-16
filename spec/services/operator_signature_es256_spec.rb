# frozen_string_literal: true

require "rails_helper"

# The signature of a passport stays EdDSA (docs/Integrity.md section 10) even
# though bearer tokens and the write log take ES256: an ES256 JWS is refused,
# and an owner whose document key is P-256 cannot sign a passport yet.
RSpec.describe OperatorSignature do
  include ActiveSupport::Testing::TimeHelpers

  around { |example| travel_to(Time.utc(2026, 12, 2, 12)) { example.run } }

  let(:p256_owner) { "did:oyd:zQmSignatureP256Owner" }
  let(:p256_key)   { OpenSSL::PKey::EC.generate("prime256v1") }
  let(:passport)   { { "digitalProductPassportId" => "did:oyd:zQmPassport", "elements" => [] } }

  def b64(bytes) = Base64.urlsafe_encode64(bytes, padding: false)

  def es256_jws(kid: "#{p256_owner}#key-doc")
    head = b64(JSON.generate({ "alg" => "ES256", "kid" => kid }))
    body = b64(JSON.generate(passport))
    der = p256_key.sign(OpenSSL::Digest.new("SHA256"), "#{head}.#{body}")
    "#{head}.#{body}.#{b64(OpenSSL::ASN1.decode(der).value.map { |n| n.value.to_s(2).rjust(32, "\x00".b) }.join)}"
  end

  before do
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    allow(DidTokenVerifier).to receive(:resolve_document_key).with(p256_owner)
      .and_return(DidDocumentKey::P256_PREFIX + p256_key.public_key.to_octet_string(:uncompressed))
  end

  after { Rails.cache.clear }

  it "refuses an ES256 JWS, even one that verifies with the owner's P-256 key" do
    compact = es256_jws
    typed = DidTokenVerifier.document_key_for(p256_owner)
    parsed = CompactJws.parse(compact)

    expect(typed.refusal("ES256", parsed.signing_input, parsed.signature)).to be_nil
    expect { described_class.parse(compact) }.to raise_error(described_class::Refused, 'alg is "ES256", expected EdDSA')
    expect(described_class.valid?(parsed, typed.key)).to be(false)
    expect(described_class.valid?(parsed, typed)).to be(false)
  end

  it "refuses an EdDSA JWS of an owner whose document key is P-256: no Ed25519 key to check it with" do
    dpp = instance_double(Dpp, pod?: false, owner_did: p256_owner)
    compact = CompactJws.sign(JSON.generate(passport), Ed25519::SigningKey.generate, kid: "#{p256_owner}#key-doc")

    expect { described_class.accept!(dpp, compact, actor: p256_owner) }
      .to raise_error(described_class::Refused, "#{p256_owner} cannot be resolved, so the signature cannot be checked")
  end
end
