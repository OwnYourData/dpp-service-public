# frozen_string_literal: true

require "rails_helper"

# The document key of a did:oyd with its type, and the one algorithm that goes
# with it: shared by the token verifier and bin/verify_writes.
RSpec.describe DidDocumentKey do
  let(:ed25519)  { Ed25519::SigningKey.new(Digest::SHA256.digest("document-key/ed25519")) }
  let(:p256)     { OpenSSL::PKey::EC.generate("prime256v1") }
  let(:input)    { "aGVhZGVy.cGF5bG9hZA" }
  let(:point)    { p256.public_key.to_octet_string(:uncompressed) }

  def r_and_s(der) = OpenSSL::ASN1.decode(der).value.map { |n| n.value.to_s(2).rjust(32, "\x00".b) }.join
  def es256(text) = r_and_s(p256.sign(OpenSSL::Digest.new("SHA256"), text))

  describe ".classify" do
    it "reads an Ed25519 key, also with the length byte of oydid before 0.5.6" do
      expect(described_class.classify(described_class::ED25519_PREFIX + ed25519.verify_key.to_bytes))
        .to eq([described_class::ED25519, ed25519.verify_key.to_bytes])
      expect(described_class.classify("\xED\x20".b + ed25519.verify_key.to_bytes).first).to eq(described_class::ED25519)
    end

    it "reads a P-256 point, uncompressed or compressed, as the uncompressed point" do
      compressed = p256.public_key.to_octet_string(:compressed)

      expect(described_class.classify(described_class::P256_PREFIX + point)).to eq([described_class::P256, point])
      expect(described_class.classify(described_class::P256_PREFIX + compressed)).to eq([described_class::P256, point])
    end

    it "names the codec of a key of another type, and has nothing for no key" do
      expect(described_class.classify("\xE7\x01".b + ("\x02".b * 33))).to eq(["unsupported codec 0xe701", nil])
      expect(described_class.classify(nil)).to be_nil
    end

    it "refuses a P-256 key that is not a point on the curve" do
      off_curve = described_class::P256_PREFIX + "\x04".b + ("\x01".b * 64)

      expect { described_class.classify(off_curve) }.to raise_error(described_class::Invalid, /not a P-256 point/)
      expect(described_class.from_multicodec(off_curve)).to be_nil
    end
  end

  describe "Key#refusal" do
    let(:p256_key)    { described_class.from_multicodec(described_class::P256_PREFIX + point) }
    let(:ed25519_key) { described_class.from_multicodec(described_class::ED25519_PREFIX + ed25519.verify_key.to_bytes) }

    it "takes EdDSA with an Ed25519 key and ES256 (r || s) with a P-256 key" do
      expect(ed25519_key.refusal("EdDSA", input, ed25519.sign(input))).to be_nil
      expect(p256_key.refusal("ES256", input, es256(input))).to be_nil
    end

    it "refuses an algorithm that does not match the key" do
      expect(ed25519_key.refusal("ES256", input, es256(input))).to eq('alg "ES256" does not match the Ed25519 key (expected EdDSA)')
      expect(p256_key.refusal("EdDSA", input, ed25519.sign(input))).to eq('alg "EdDSA" does not match the P-256 key (expected ES256)')
      %w[none HS256 ES384].each { |alg| expect(p256_key.refusal(alg, input, es256(input))).to match(/does not match/) }
    end

    it "refuses a DER signature and a signature over something else" do
      der = p256.sign(OpenSSL::Digest.new("SHA256"), input)

      expect(p256_key.refusal("ES256", input, der)).to match(/has #{der.bytesize} bytes.*DER is not accepted/)
      expect(p256_key.refusal("ES256", input, es256("#{input}x"))).to eq("the signature is not valid")
      expect(ed25519_key.refusal("EdDSA", input, ed25519.sign("#{input}x"))).to eq("the signature is not valid")
      expect(ed25519_key.refusal("EdDSA", input, "short")).to eq("the signature is not valid")
    end

    it "refuses everything for a key of a type it does not verify" do
      unsupported = described_class.build("unsupported codec 0xe701", nil)

      expect(unsupported).not_to be_supported
      expect(unsupported.refusal("ES256", input, es256(input))).to eq("the key is unsupported codec 0xe701, which is not supported")
    end
  end
end
