# frozen_string_literal: true

require "rails_helper"

# The EU profile of the compressed representation: a passport that names the
# EU core specification from major version 2 on in contentSpecificationIds
# gets language maps and the instance-status codes in its compressed form.
RSpec.describe DppRepresentation, "EU profile" do
  let(:core)     { "https://repository.product-passport.ec.europa.eu/semantics/core/2.0.0" }
  let(:product)  { "https://repository.product-passport.ec.europa.eu/semantics/products/batteries/2.0.0" }

  let(:languages) do
    { "elementId" => "extinguishingAgent", "objectType" => "MultiLanguageDataElement",
      "value" => [{ "language" => "en-GB", "value" => "Water" },
                  { "language" => "de-AT", "value" => "Wasser" },
                  { "language" => "en-GB", "value" => "Ignored, the first one counts" },
                  { "value" => "no language tag" }] }
  end

  def passport(ids, status: "Active")
    { "digitalProductPassportId" => "did:oyd:zQmExample",
      "uniqueProductIdentifier" => "https://dpp.example.org/01/09520123456788/21/000001",
      "granularity" => "item", "dppSchemaVersion" => "EN 18223:2026", "dppStatus" => status,
      "lastUpdated" => "2026-12-30T10:00:00Z", "economicOperatorId" => "did:oyd:zQmOperator",
      "contentSpecificationIds" => ids,
      "elements" => [
        { "elementId" => "notInUseTemperatureRange", "objectType" => "DataElementCollection",
          "elements" => [languages.merge("elementId" => "notInUseTemperatureRangeTest")] },
        languages
      ] }
  end

  it "turns language and value lists into maps keyed by language tag, at every level" do
    compressed = described_class.passport(passport([core, product]), "compressed")

    expect(compressed["extinguishingAgent"]).to eq("en-GB" => "Water", "de-AT" => "Wasser")
    expect(compressed["notInUseTemperatureRange"]["notInUseTemperatureRangeTest"])
      .to eq("en-GB" => "Water", "de-AT" => "Wasser")
  end

  it "gives dppStatus as the code of the EU instance-status vocabulary" do
    expect(described_class.passport(passport([core]), "compressed")["dppStatus"]).to eq("validStatus")
    expect(described_class.passport(passport([core], status: "Archived"), "compressed")["dppStatus"])
      .to eq("invalidStatus")
  end

  it "leaves the full representation as EN 18223:2026 has it" do
    document = passport([core, product])

    expect(described_class.passport(document, "full")).to eq(document)
  end

  it "applies to a single element read out of such a passport" do
    document = passport([core])

    expect(described_class.element(languages, "compressed", document: document))
      .to eq("en-GB" => "Water", "de-AT" => "Wasser")
  end

  it "does not apply to other contentSpecificationIds" do
    [["EN 18223:2026"], ["https://repository.product-passport.ec.europa.eu/semantics/core/1.0.0"],
     ["https://repository.product-passport.ec.europa.eu/core/2.0.0"], [], nil, "#{core}"].each do |ids|
      compressed = described_class.passport(passport(ids), "compressed")

      expect(compressed["dppStatus"]).to eq("Active"), ids.inspect
      expect(compressed["extinguishingAgent"].first).to eq("language" => "en-GB", "value" => "Water"), ids.inspect
    end
  end

  it "applies from major version 2 on, also to later releases" do
    later = "https://repository.product-passport.ec.europa.eu/semantics/core/3.1.0"

    expect(described_class.eu_profile?(passport([later]))).to be(true)
  end

  it "maps the status of a passport stored without elements as well" do
    stored = passport([core]).except("elements").merge("extinguishingAgent" => { "en-GB" => "Water" })

    expect(described_class.passport(stored, "compressed"))
      .to eq(stored.merge("dppStatus" => "validStatus"))
  end
end
