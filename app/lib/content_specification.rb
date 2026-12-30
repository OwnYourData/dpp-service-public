# frozen_string_literal: true

require "time"
require "yaml"

# The contentSpecificationIds of a passport (EN 18223:2026 Table 1), checked
# on every write where they name a specification of the European Commission's
# semantic artefacts for digital product passports.
#
# Those artefacts come in three levels -- a core for every product, a product,
# and a subgroup of a product -- and the EU registry selects by these
# identifiers the artefacts it validates a passport against. A passport that
# names them therefore has to name them so that the registry can use them:
#
#   * exactly one core, at most one product, at most one subgroup;
#   * a product needs the core, a subgroup needs its product, and a product
#     that has subgroups needs one of them;
#   * the three share the major version;
#   * every release is one this service knows (config/content_specifications.yml)
#     and is valid when the passport names it;
#   * where the subgroup fixes a category element (batteryCategory for
#     batteries), a passport that carries that element carries the category of
#     the subgroup.
#
# An identifier outside the artefacts' repository ("EN 18223:2026", say) is
# not checked and stays allowed; so does a passport without the attribute.
# Only the entries under the repository's address are looked at.
#
# Validity is checked when the identifiers are set or changed. A later write
# that leaves them as they are is not refused because a release has meanwhile
# reached the end of its validity: the passport would otherwise become
# impossible to correct.
#
# Plain Ruby, no Rails.
module ContentSpecification
  class InvalidError < StandardError; end

  CONFIG = File.expand_path("../../config/content_specifications.yml", __dir__)
  VERSION = /\A(\d+)\.(\d+)\.(\d+)\z/

  Entry = Struct.new(:level, :product, :subgroup, :version, :id, keyword_init: true) do
    def major = version[VERSION, 1].to_i
  end

  module_function

  def config
    @config ||= YAML.safe_load_file(CONFIG, permitted_classes: [Time, Date])
  end

  def base = config.fetch("base")

  # Raises InvalidError when +document+ names EU specifications in a way the
  # rules above refuse. +previous+: the contentSpecificationIds the passport had
  # before this write, nil on a create.
  def check!(document, previous: nil, at: Time.now.utc)
    ids = document.is_a?(Hash) ? document["contentSpecificationIds"] : nil
    return unless ids.is_a?(Array)

    named = ids.select { |id| id.is_a?(String) && id.start_with?(base) }
    return if named.empty?

    refuse("contentSpecificationIds names #{duplicates(named).first} more than once") if duplicates(named).any?

    entries = named.map { |id| parse(id) }
    check_levels!(entries)
    entries.each { |entry| known!(entry, at: (previous == ids ? nil : at)) }
    check_category!(document, entries)
  end

  # The entry an identifier under the repository's address stands for.
  def parse(id)
    path = id.delete_prefix(base).split("/")
    entry = case path
            in ["core", version]
              Entry.new(level: :core, version: version)
            in ["products", product, version]
              Entry.new(level: :product, product: product, version: version)
            in ["products", product, "subgroups", subgroup, version]
              Entry.new(level: :subgroup, product: product, subgroup: subgroup, version: version)
            else
              nil
            end
    if entry.nil? || !VERSION.match?(entry.version)
      refuse("#{id} in contentSpecificationIds is not the identifier of a core, a product or a subgroup " \
             "specification (#{base}core/X.Y.Z, …/products/<product>/X.Y.Z, " \
             "…/products/<product>/subgroups/<subgroup>/X.Y.Z)")
    end
    entry.id = id
    entry
  end

  def check_levels!(entries)
    core     = entries.select { |e| e.level == :core }
    products = entries.select { |e| e.level == :product }
    groups   = entries.select { |e| e.level == :subgroup }

    refuse("contentSpecificationIds names a product or subgroup specification without the core") if core.empty?
    refuse("contentSpecificationIds names more than one core specification") if core.size > 1
    refuse("contentSpecificationIds names more than one product specification") if products.size > 1
    refuse("contentSpecificationIds names more than one subgroup specification") if groups.size > 1

    product = products.first
    group   = groups.first
    if group && product.nil?
      refuse("contentSpecificationIds names the subgroup #{group.id} without the specification of its product")
    end
    if group && group.product != product.product
      refuse("the subgroup #{group.id} does not belong to the product #{product.id}")
    end
    if product && group.nil? && product_config(product)&.fetch("subgroup_required", false)
      refuse("the product #{product.id} has subgroups, and contentSpecificationIds names none of them")
    end

    majors = entries.map(&:major).uniq
    return if majors.size == 1

    refuse("the specifications in contentSpecificationIds are of different major versions " \
           "(#{entries.map(&:version).join(', ')})")
  end

  # The release has to be listed and, when +at+ is given, valid at that time.
  def known!(entry, at:)
    release = releases_of(entry).find { |r| r["version"].to_s == entry.version }
    refuse("#{entry.id} in contentSpecificationIds is not a release this service knows") if release.nil?
    return if at.nil?

    from  = time(release["valid_from"])
    until_ = time(release["valid_until"])
    return if (from.nil? || at >= from) && (until_.nil? || at < until_)

    refuse("#{entry.id} in contentSpecificationIds is not valid on #{at.utc.iso8601} " \
           "(valid from #{from&.utc&.iso8601 || '-'} until #{until_&.utc&.iso8601 || 'further notice'})")
  end

  def check_category!(document, entries)
    group = entries.find { |e| e.level == :subgroup }
    return if group.nil?

    product = product_config(group)
    expected = product&.dig("subgroups", group.subgroup, "category")
    element  = product&.fetch("category_element", nil)
    return if expected.nil? || element.nil?

    value = top_level_value(document, element)
    return if value.nil? || value == expected

    refuse("#{element} is #{value.inspect}, but the subgroup #{group.id} is for #{expected.inspect}")
  end

  # The value of a data element on the top level, in the full form (a
  # SingleValuedDataElement in "elements") or in the compressed one.
  def top_level_value(document, element_id)
    if document["elements"].is_a?(Array)
      node = document["elements"].find { |e| e.is_a?(Hash) && e["elementId"] == element_id }
      node.is_a?(Hash) ? node["value"] : nil
    else
      document[element_id]
    end
  end

  def releases_of(entry)
    case entry.level
    when :core then Array(config["core"])
    when :product then Array(product_config(entry)&.fetch("releases", nil))
    else Array(product_config(entry)&.dig("subgroups", entry.subgroup, "releases"))
    end
  end

  def product_config(entry) = config.dig("products", entry.product)

  def duplicates(list) = list.tally.select { |_, n| n > 1 }.keys

  def time(value)
    case value
    when nil, "" then nil
    when Time then value
    when Date then value.to_time
    else Time.iso8601(value.to_s)
    end
  end

  def refuse(message) = raise(InvalidError, message)
end
