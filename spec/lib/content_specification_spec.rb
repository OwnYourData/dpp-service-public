# frozen_string_literal: true

require "rails_helper"

RSpec.describe ContentSpecification do
  let(:base)    { "https://repository.product-passport.ec.europa.eu/semantics/" }
  let(:core)    { "#{base}core/2.0.0" }
  let(:battery) { "#{base}products/batteries/2.0.0" }
  let(:lmt)     { "#{base}products/batteries/subgroups/lmt/2.0.0" }
  let(:evb)     { "#{base}products/batteries/subgroups/evb/2.0.0" }
  let(:at)      { Time.utc(2026, 12, 30) }

  def document(ids, category: "lightMeansOfTransportBattery")
    elements = category ? [{ "elementId" => "batteryCategory", "objectType" => "SingleValuedDataElement",
                             "valueDataType" => "xsd:string", "value" => category }] : []
    { "contentSpecificationIds" => ids, "elements" => elements }
  end

  def check(ids, **options)
    described_class.check!(document(ids, **options.slice(:category)), at: at, previous: options[:previous])
  end

  def refusal(ids, **options)
    check(ids, **options)
    nil
  rescue ContentSpecification::InvalidError => e
    e.message
  end

  it "accepts core, product and subgroup of release 2.0.0" do
    expect { check([core, battery, lmt]) }.not_to raise_error
  end

  it "leaves identifiers outside the repository, and passports without any, alone" do
    expect { check(["EN 18223:2026"]) }.not_to raise_error
    expect { check([]) }.not_to raise_error
    expect { described_class.check!({ "elements" => [] }, at: at) }.not_to raise_error
    expect { described_class.check!({ "contentSpecificationIds" => "EN 18223:2026" }, at: at) }.not_to raise_error
    expect { check(["EN 18223:2026", core, battery, lmt]) }.not_to raise_error
  end

  it "accepts the core alone" do
    expect { check([core], category: nil) }.not_to raise_error
  end

  it "refuses a product or subgroup without the core" do
    expect(refusal([battery, lmt])).to include("without the core")
  end

  it "refuses a battery without its subgroup, and a subgroup without its product" do
    expect(refusal([core, battery])).to include("has subgroups")
    expect(refusal([core, lmt])).to include("without the specification of its product")
  end

  it "refuses two of a level and a name given twice" do
    expect(refusal([core, battery, lmt, evb], category: nil)).to include("more than one subgroup")
    expect(refusal([core, core, battery, lmt])).to include("more than once")
  end

  it "refuses a subgroup of another product" do
    expect(refusal([core, "#{base}products/textiles/2.0.0", lmt])).to include("does not belong")
    expect(refusal([core, "#{base}products/textiles/2.0.0"], category: nil)).to include("not a release this service knows")
    expect(refusal([core, battery, "#{base}products/textiles/subgroups/lmt/2.0.0"])).to include("does not belong")
  end

  it "refuses unknown releases, unknown shapes and mixed major versions" do
    expect(refusal(["#{base}core/2.1.0", battery, lmt])).to include("not a release this service knows")
    expect(refusal(["#{base}core/2.0"])).to include("is not the identifier")
    expect(refusal(["#{base}vocabs/x"])).to include("is not the identifier")
    expect(refusal(["#{base}core/3.0.0", battery, lmt])).to include("different major versions")
  end

  it "refuses a release before its validity begins, unless the passport already named it" do
    early = Time.utc(2026, 11, 1)
    ids = [core, battery, lmt]

    expect { described_class.check!(document(ids), at: early) }
      .to raise_error(ContentSpecification::InvalidError, /is not valid on 2026-11-01/)
    expect { described_class.check!(document(ids), at: early, previous: ids) }.not_to raise_error
  end

  it "refuses a category that does not match the subgroup, in the full and in the compressed form" do
    expect(refusal([core, battery, lmt], category: "electricVehicleBattery")).to include("batteryCategory")
    compressed = { "contentSpecificationIds" => [core, battery, evb], "batteryCategory" => "industrialBattery" }
    expect { described_class.check!(compressed, at: at) }.to raise_error(ContentSpecification::InvalidError)
  end

  it "accepts a passport that does not carry the category yet" do
    expect { check([core, battery, lmt], category: nil) }.not_to raise_error
  end
end
