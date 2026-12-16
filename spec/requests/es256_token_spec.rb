# frozen_string_literal: true

require "rails_helper"

# An economic operator whose document key is P-256 — held, say, in a secure
# element or an HSM — writes with ES256 tokens. Here the verifier is the real
# one; only the DID resolution is stubbed. The tokens bind every write to its
# request (rqh), as required from DPP_REQUEST_BINDING_FROM on.
RSpec.describe "Writing with an ES256 token", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  around { |example| travel_to(Time.utc(2026, 12, 1, 18, 0, 0)) { example.run } }

  let(:owner)      { "did:oyd:zQmP256EconomicOperator" }
  let(:owner_key)  { OpenSSL::PKey::EC.generate("prime256v1") }
  let(:ed_owner)   { "did:oyd:zQmEd25519EconomicOperator" }
  let(:ed_key)     { Ed25519::SigningKey.generate }
  let(:audience)   { "https://dpp-service.example" }
  let(:dpp_id)     { "https://dpp.lumina.example/01/09520123456788/21/8301" }
  let(:product_id) { "https://id.lumina.example/01/09520123456788/21/8301" }
  let(:enc)        { CGI.escape(dpp_id) }

  def document(brand: "Lumina")
    { "digitalProductPassportId" => dpp_id, "uniqueProductIdentifier" => product_id, "granularity" => "item",
      "dppSchemaVersion" => "EN 18223:2026", "economicOperatorId" => owner,
      "elements" => [{ "elementId" => "BrandName", "objectType" => "SingleValuedDataElement", "value" => brand }] }
  end

  def token_for(method, path, raw, as: owner, key: owner_key, alg: "ES256")
    now = Time.now.to_i
    claims = { "iss" => as, "sub" => as, "aud" => audience, "iat" => now, "exp" => now + 120,
               "jti" => SecureRandom.hex(8), "rqh" => RequestBinding.digest(method, path, raw) }
    JWT.encode(claims, key, alg, { "kid" => "#{as}#key-doc", "typ" => "JWT" })
  end

  def write(method, path, body, content_type: "application/json", **token_options)
    raw = body.nil? ? "" : JSON.generate(body)
    token = token_for(method.to_s.upcase, path, raw, **token_options)
    send(method, path, params: raw,
                       headers: { "Content-Type" => content_type, "Authorization" => "Bearer #{token}" })
  end

  before do
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    allow(DidTokenVerifier).to receive(:enabled?).and_return(true)
    allow(DidTokenVerifier).to receive(:audience).and_return(audience)
    allow(RequestBinding).to receive(:required_from).and_return(Date.new(2026, 12, 1))
    allow(DidTokenVerifier).to receive(:resolve_document_key) do |did|
      case did
      when owner    then DidTokenVerifier::P256_PREFIX + owner_key.public_key.to_octet_string(:uncompressed)
      when ed_owner then DidTokenVerifier::ED25519_PREFIX + ed_key.verify_key.to_bytes
      end
    end
  end

  after { Rails.cache.clear }

  it "creates, changes, reads and deletes a passport, owned by the P-256 DID" do
    write(:post, "/dpp/v1/dpps", document)
    expect(response).to have_http_status(:created)
    expect(Dpp.find(dpp_id).owner_did).to eq(owner)

    write(:patch, "/dpp/v1/dpps/#{enc}/elements/BrandName", { "value" => "Lumina Prime" },
          content_type: "application/merge-patch+json")
    expect(response).to have_http_status(:ok)

    get "/dpp/v1/dpps/#{enc}"
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Lumina Prime")

    write(:delete, "/dpp/v1/dpps/#{enc}", nil)
    expect(response).to have_http_status(:no_content)

    expect(WriteEvent.where(phase: "request").pluck(:issuer, :bound).uniq).to eq([[owner, true]])
  end

  it "refuses an ES256 token whose rqh names another body" do
    raw = JSON.generate(document)
    token = token_for("POST", "/dpp/v1/dpps", JSON.generate(document(brand: "Other")))
    post "/dpp/v1/dpps", params: raw, headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:unauthorized)
    expect(Dpp.count).to eq(0)
  end

  it "refuses an EdDSA token presented for the P-256 DID" do
    write(:post, "/dpp/v1/dpps", document, key: Ed25519::SigningKey.generate, alg: "EdDSA")

    expect(response).to have_http_status(:unauthorized)
    expect(response.headers["WWW-Authenticate"]).to include("invalid_token")
    expect(Dpp.count).to eq(0)
  end

  it "does not let an Ed25519 DID change a passport of the P-256 DID" do
    write(:post, "/dpp/v1/dpps", document)
    write(:patch, "/dpp/v1/dpps/#{enc}/elements/BrandName", { "value" => "Taken" },
          content_type: "application/merge-patch+json", as: ed_owner, key: ed_key, alg: "EdDSA")

    expect(response).to have_http_status(:forbidden)
  end
end
