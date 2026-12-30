# frozen_string_literal: true

require "rails_helper"

# A battery passport that names the EU semantic artefacts 2.0.0 in
# contentSpecificationIds: written like any other passport, checked by
# ContentSpecification, and read at its product identifier in the EU form
# (the compressed representation in the EU profile, DppRepresentation).
RSpec.describe "EU battery passport", type: :request do
  let(:carrier_host) { "dpp.example.org" }
  let(:operator)     { "did:oyd:zQmPPwHJK1NHBz3BS89StWsfrH4pzkyqwJiK94zVj25wXUS" }
  let(:token)  { "Bearer #{JWT.encode({ sub: operator }, nil, 'none')}" }
  let(:auth)   { { "Content-Type" => "application/json", "Authorization" => token } }
  let(:patch_headers) { auth.merge("Content-Type" => "application/merge-patch+json") }

  let(:source) do
    JSON.parse(Rails.root.join("spec/fixtures/representation-vectors/source-eu-battery-lmt.json").read)
  end
  let(:document) do
    source.except("dppStatus", "lastUpdated")
          .merge("digitalProductPassportId" => "https://#{carrier_host}/passports/LMT-0001",
                 "economicOperatorId" => operator)
  end
  let(:product_id) { document["uniqueProductIdentifier"] }
  let(:path)       { URI(product_id).path }
  let(:enc)        { ERB::Util.url_encode(document["digitalProductPassportId"]) }
  let(:as_json)    { { "Accept" => "application/json" } }
  let(:ids)        { document["contentSpecificationIds"] }

  def json = JSON.parse(response.body)

  def create(body = document)
    post "/dpp/v1/dpps", params: body.to_json, headers: auth
  end

  def on_carrier
    host! carrier_host
    yield
  ensure
    host! "www.example.com"
  end

  before { allow(CarrierHosts).to receive(:list).and_return([carrier_host]) }

  describe "read" do
    before do
      create
      expect(response).to have_http_status(:created)
    end

    it "answers the product identifier in the EU form, without a parameter" do
      on_carrier { get path, headers: as_json }

      expect(response).to have_http_status(:ok)
      expect(json).not_to have_key("elements")
      expect(json["dppStatus"]).to eq("validStatus")
      expect(json["contentSpecificationIds"]).to eq(ids)
      expect(json["extinguishingAgent"]).to eq(
        "en-GB" => "Large amounts of water; class D powder for small fires",
        "de-AT" => "Viel Wasser; Metallbrandpulver der Klasse D für kleine Brände"
      )
      expect(json["batteryWeight"]).to eq("unit" => "kilogram", "value" => 3.2)
      expect(json["batteryChemistry"]).to eq([{ "value" => "lithiumIonNMC" }])
      expect(json["separateCollectionSymbol"]).to be(true)
      expect(json["expectedLifetimeCycles"]).to eq(800)
    end

    it "keeps the full representation as EN 18223:2026 has it" do
      on_carrier { get path, params: { representation: "full" }, headers: as_json }

      expect(json["dppStatus"]).to eq("Active")
      expect(json["contentSpecificationIds"]).to eq(ids)
      agent = json["elements"].find { |e| e["elementId"] == "extinguishingAgent" }
      expect(agent["objectType"]).to eq("MultiLanguageDataElement")
      expect(agent["value"].first).to eq("language" => "en-GB",
                                         "value" => "Large amounts of water; class D powder for small fires")
    end

    it "gives the same form on ReadDPPById and ReadDPPByProductId" do
      on_carrier { get path, headers: as_json }
      carrier = json

      get "/dpp/v1/dpps/#{enc}", headers: as_json
      expect(json).to eq(carrier)

      get "/dpp/v1/dppsByProductId/#{ERB::Util.url_encode(product_id)}", headers: as_json
      expect(json).to eq(carrier)
    end

    it "answers a data element read in the EU form" do
      get "/dpp/v1/dpps/#{enc}/elements/extinguishingAgent", headers: as_json

      expect(response).to have_http_status(:ok)
      expect(json).to include("en-GB", "de-AT")
    end
  end

  describe "write" do
    it "refuses contentSpecificationIds the registry could not use, before anything is minted" do
      create(document.merge("contentSpecificationIds" => ids.first(2)))

      expect(response).to have_http_status(:bad_request)
      expect(response.body).to include("has subgroups")
      expect(Dpp.count).to eq(0)
    end

    it "refuses a category that contradicts the subgroup" do
      elements = document["elements"].map do |e|
        e["elementId"] == "batteryCategory" ? e.merge("value" => "electricVehicleBattery") : e
      end
      create(document.merge("elements" => elements))

      expect(response).to have_http_status(:bad_request)
      expect(response.body).to include("batteryCategory")
    end

    it "checks a correction like a create and leaves the passport as it was on a refusal" do
      create
      patch "/dpp/v1/dpps/#{enc}", params: { "contentSpecificationIds" => [ids.first] + ids.last(1) }.to_json,
                                   headers: patch_headers

      expect(response).to have_http_status(:bad_request)
      expect(Dpp.find(document["digitalProductPassportId"]).to_document["contentSpecificationIds"]).to eq(ids)
    end

    it "sets contentSpecificationIds in a correction, and the EU form follows them" do
      create
      patch "/dpp/v1/dpps/#{enc}", params: { "contentSpecificationIds" => ["EN 18223:2026"] }.to_json,
                                   headers: patch_headers
      expect(response).to have_http_status(:ok)

      get "/dpp/v1/dpps/#{enc}", headers: as_json
      expect(json["contentSpecificationIds"]).to eq(["EN 18223:2026"])
      expect(json["dppStatus"]).to eq("Active")
      expect(json["extinguishingAgent"]).to be_an(Array)
    end
  end

  it "carries contentSpecificationIds in the public and in the controlled part alike" do
    restricted = %w[cycleLifeReferenceTest expectedLifetimeCycles]
    public_part, controlled_part = PassportSplit.split(source) { |p| restricted.include?(p) }

    expect(public_part["contentSpecificationIds"]).to eq(ids)
    expect(controlled_part["contentSpecificationIds"]).to eq(ids)
    expect(PassportSplit.merge(public_part, controlled_part)["contentSpecificationIds"]).to eq(ids)
  end
end
