# frozen_string_literal: true

require "uri"

# The two representations of a passport a client chooses between with the
# "representation" query flag of EN 18222:2026 8.1, and the one conversion
# between them.
#
#   full        the expanded serialization of EN 18223:2026 Annex A: the header
#               attributes of Table 1, then the data elements in "elements",
#               each an object carrying its metadata (elementId, objectType,
#               dictionaryReference, valueDataType) and, for a container, its
#               children in "elements" again. Passports are stored in this form,
#               and a custodian serves it.
#   compressed  the serialization of EN 18223:2026 5.2: the header attributes as
#               they are, every data element as a member of the passport object
#               under its elementId (5.2.2), without the metadata a data
#               dictionary carries, each class in its plain JSON shape
#               (5.2.5 to 5.2.9). The default when the flag is absent (8.1).
#
# Only full -> compressed exists. The compressed form leaves out what a
# dictionary holds, so there is no way back, and none is needed: documents are
# kept full and converted on the way out. A document that was stored without
# "elements" is already compressed and is returned as it is in both cases.
#
# The EU profile. A passport whose contentSpecificationIds name the core
# specification of the European Commission's semantic artefacts from major
# version 2 on (https://repository.product-passport.ec.europa.eu/semantics/
# core/X.Y.Z, X >= 2) follows those artefacts in its compressed form, which
# depart from EN 18223:2026 in two places:
#
#   * a MultiLanguageDataElement is an object keyed by language tag,
#     { "en-IE": "...", "de-AT": "..." }, instead of a list of language and
#     value -- the departure the Commission's Semantic Data Guide declares;
#   * dppStatus is a code of their instance-status vocabulary: "Active" is
#     "validStatus", "Archived" is "invalidStatus".
#
# The full representation stays EN 18223:2026 for every passport; the profile
# is a rule of the conversion and nothing else.
#
# Plain Ruby, no Rails: pod-dpp serves the same EN 18222 read paths and carries
# a copy of this file and of ElementIdPath. Both are held to the vectors in
# spec/fixtures/representation-vectors, which pod-dpp runs as well.
module DppRepresentation
  FULL       = "full"
  COMPRESSED = "compressed"
  VALUES     = [COMPRESSED, FULL].freeze
  DEFAULT    = COMPRESSED

  class InvalidError < StandardError; end

  # The core specification of the EU semantic artefacts; the profile applies
  # from major version 2 on.
  EU_CORE = %r{\Ahttps://repository\.product-passport\.ec\.europa\.eu/semantics/core/(\d+)\.\d+\.\d+\z}
  EU_CORE_MAJOR = 2
  # dppStatus as EN 18223:2026 has it -> the code of the EU instance-status
  # vocabulary. Any other value is left as it is.
  EU_STATUS = { "Active" => "validStatus", "Archived" => "invalidStatus" }.freeze

  # Element metadata that 5.2.2 leaves to the data dictionary, plus the two keys
  # the expanded form needs to say which element an object is and of what class.
  METADATA = %w[elementId objectType dictionaryReference valueDataType].freeze

  # The classes whose items are listed rather than named. Annex A shows the items
  # of a multi-valued element both in "elements" (Example 1) and in "value"
  # (Example 4); both are read.
  LISTS = %w[MultiValuedDataElement MultiLanguageDataElement].freeze

  module_function

  # The flag as the client sent it, or the default when it sent none. 8.1 names
  # exactly two values, so anything else -- another spelling of them included --
  # is refused rather than guessed at.
  def parse(raw)
    return DEFAULT if raw.nil?
    return raw if raw.is_a?(String) && VALUES.include?(raw)

    raise InvalidError,
          "representation has to be \"compressed\" or \"full\" (EN 18222:2026 8.1), " \
          "got #{raw.is_a?(String) ? raw.inspect : 'a structured value'}"
  end

  # A whole passport in the requested representation.
  def passport(document, representation)
    return document if representation == FULL

    compressed = compress_document(document)
    eu_profile?(document) ? eu_header(compressed) : compressed
  end

  # One element of +document+ in the requested representation. The element is
  # converted only if the document it came from is in the full form; out of a
  # compressed document it already is what the compressed form says it is.
  def element(element, representation, document:)
    return element if representation == FULL || !full?(document)

    compress_element(element, eu: eu_profile?(document))
  end

  # Whether +document+ declares an EU core specification from major version 2
  # on in its contentSpecificationIds.
  def eu_profile?(document)
    return false unless document.is_a?(Hash) && document["contentSpecificationIds"].is_a?(Array)

    document["contentSpecificationIds"].any? do |id|
      match = id.is_a?(String) && EU_CORE.match(id)
      match && match[1].to_i >= EU_CORE_MAJOR
    end
  end

  # +url+ with representation=full in its query, replacing any other value. For
  # the parties that need the stored form from an EN 18222 read path: the
  # payload commitment binds the full representation (docs/Integrity.md
  # section 4), and a serviceEndpoint names the resource, not a representation.
  def full_url(url)
    uri = URI.parse(url.to_s)
    query = URI.decode_www_form(uri.query.to_s).reject { |key, _| key == "representation" }
    uri.query = URI.encode_www_form(query + [["representation", FULL]])
    uri.to_s
  end

  def full?(document)
    document.is_a?(Hash) && document["elements"].is_a?(Array)
  end

  # 5.2.4: one JSON object, the header first, then the data elements under their
  # elementIds. A header attribute keeps its place if an element carries the
  # same name; ElementIdPath never selects such a name at the top level either.
  def compress_document(document)
    return document unless full?(document)

    header = document.except("elements")
    header.merge(compress_members(document["elements"], eu: eu_profile?(document)).except(*header.keys))
  end

  # The header of a compressed passport in the EU profile.
  def eu_header(document)
    status = document["dppStatus"]
    return document unless status.is_a?(String) && EU_STATUS.key?(status)

    document.merge("dppStatus" => EU_STATUS[status])
  end

  # One data element in its compressed shape -- the value it has under its
  # elementId in the compressed passport. +eu+: in the EU profile.
  def compress_element(element, eu: false)
    return element unless element.is_a?(Hash)

    case element["objectType"]
    when "DataElementCollection"    then compress_members(children(element), eu: eu)  # 5.2.5
    when "SingleValuedDataElement"  then element["value"]                             # 5.2.6
    when "MultiValuedDataElement"   then children(element).map { |item| compress_element(item, eu: eu) } # 5.2.7
    when "MultiLanguageDataElement" then eu ? language_map(children(element)) : children(element) # 5.2.9
    when "RelatedResource"          then element.except(*METADATA)                    # 5.2.8
    else infer(element, eu: eu)
    end
  end

  # Children of a container, keyed by their elementId (5.2.2). Table 2 makes the
  # elementId mandatory and unique within its level; a child without one has no
  # key in the compressed form and is left out.
  def compress_members(children, eu: false)
    Array(children).each_with_object({}) do |child, members|
      next unless child.is_a?(Hash) && child["elementId"].is_a?(String)

      members[child["elementId"]] = compress_element(child, eu: eu)
    end
  end

  # The items of a MultiLanguageDataElement as the EU profile has them: one
  # member per language tag. An item without a language tag has no key and is
  # left out; of two items with the same tag the first counts.
  def language_map(items)
    Array(items).each_with_object({}) do |item, map|
      next unless item.is_a?(Hash) && item["language"].is_a?(String)

      map[item["language"]] = item["value"] unless map.key?(item["language"])
    end
  end

  def children(element)
    return element["elements"] if element["elements"].is_a?(Array)
    return element["value"] if element["value"].is_a?(Array) && LISTS.include?(element["objectType"])

    []
  end

  # An object without an objectType: a container if it has children, a value if
  # it is an element with one, otherwise an object of its own (a related
  # resource, a MultiLanguageValue) without the dictionary metadata.
  def infer(element, eu: false)
    return compress_members(element["elements"], eu: eu) if element["elements"].is_a?(Array)
    return element["value"] if element.key?("elementId") && element.key?("value")

    element.except(*METADATA)
  end
end
