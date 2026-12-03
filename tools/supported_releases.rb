# frozen_string_literal: true

require "rpms_rpc"
require "rpms_rpc/conformance/release_inventory"

# The oldest openrpms release this version of the gem supports, named once, in the README (rpms-rpc#724).
# CI runs the gates against the latest published openrpms YottaDB release and against this one
# (.github/workflows/openrpms-release.yml); `bundle exec rake openrpms:oldest` prints it.
module SupportedReleases
  README = File.expand_path("../README.md", __dir__)
  LINE = /^The oldest openrpms release this version supports is `(?<tag>[^`]+)`/

  class Error < StandardError; end

  module_function

  # The tag the README names; raises unless it names exactly one, and that one is a YottaDB release tag.
  def oldest(readme = File.read(README))
    tags = readme.scan(LINE).flatten
    raise Error, "README.md names the oldest supported openrpms release #{tags.size} times; it must name it once" unless tags.size == 1

    tag = tags.first
    parsed = RpmsRpc::Conformance::ReleaseInventory.parse_tag(tag)
    raise Error, "README.md's oldest supported release #{tag.inspect} is not an openrpms YottaDB release tag" unless parsed && parsed[:engine] == "yottadb"

    tag
  end
end
