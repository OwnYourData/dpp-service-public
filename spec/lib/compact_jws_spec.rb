# frozen_string_literal: true

require "rails_helper"

# The compact JWS the economic operator signs a passport with
# (docs/Integrity.md section 10), shared by the service and bin/sign_dpp and
# bin/verify_dpp.
RSpec.describe CompactJws do
  let(:key)     { Ed25519::SigningKey.new(Digest::SHA256.digest("compact-jws/key")) }
  let(:other)   { Ed25519::SigningKey.new(Digest::SHA256.digest("compact-jws/other")) }
  let(:kid)     { "did:oyd:zQmOperator#key-doc" }
  let(:payload) { %({"digitalProductPassportId":"did:oyd:zQmPassport","elements":[{"elementId":"BrandName","value":"Lümina"}]}) }

  it "signs the payload bytes as they are, with alg and kid in the protected header" do
    jws = described_class.parse(described_class.sign(payload, key, kid: kid))

    expect(jws.header).to eq("alg" => "EdDSA", "kid" => kid)
    expect(jws.payload_bytes.force_encoding(Encoding::UTF_8)).to eq(payload)
    expect(jws.payload["elements"].first["value"]).to eq("Lümina")
    expect(jws.signer).to eq("did:oyd:zQmOperator")
  end

  it "verifies with the signer's key and with no other" do
    jws = described_class.parse(described_class.sign(payload, key, kid: kid))

    expect(described_class.valid?(jws, key.verify_key)).to be(true)
    expect(described_class.valid?(jws, other.verify_key)).to be(false)
    expect(described_class.valid?(jws, nil)).to be(false)
  end

  it "does not verify a payload that was changed after signing" do
    head, _, signature = described_class.sign(payload, key, kid: kid).split(".")
    changed = described_class.encode(payload.sub("Lümina", "Lumina"))

    expect(described_class.valid?(described_class.parse("#{head}.#{changed}.#{signature}"), key.verify_key)).to be(false)
  end

  it "refuses what is not a compact JWS" do
    ["", "a.b", "a.b.c.d", "!!.b.c", ".e30.c", "#{described_class.encode('[]')}.e30.c"].each do |text|
      expect { described_class.parse(text) }.to raise_error(described_class::Malformed), text
    end
  end
  # The signature of a passport stays EdDSA (docs/Integrity.md section 10):
  # an ES256 JWS is not valid here, whatever key it comes with.
  it "takes EdDSA only, not ES256 and not a typed document key" do
    p256 = OpenSSL::PKey::EC.generate("prime256v1")
    head = described_class.encode(JSON.generate({ "alg" => "ES256", "kid" => kid }))
    body = described_class.encode(payload)
    der  = p256.sign(OpenSSL::Digest.new("SHA256"), "#{head}.#{body}")
    r_s  = OpenSSL::ASN1.decode(der).value.map { |n| n.value.to_s(2).rjust(32, "\x00".b) }.join
    es256 = described_class.parse("#{head}.#{body}.#{described_class.encode(r_s)}")
    typed = DidDocumentKey.build(DidDocumentKey::P256, p256.public_key.to_octet_string(:uncompressed))
    eddsa = described_class.parse(described_class.sign(payload, key, kid: kid))

    expect(described_class.valid?(es256, p256)).to be(false)
    expect(described_class.valid?(es256, typed)).to be(false)
    expect(described_class.valid?(es256, typed.key)).to be(false)
    expect(described_class.valid?(eddsa, DidDocumentKey.build(DidDocumentKey::ED25519, key.verify_key.to_bytes))).to be(false)
    expect(typed.refusal("ES256", es256.signing_input, es256.signature)).to be_nil
  end
end
