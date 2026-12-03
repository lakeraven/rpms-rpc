# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../tools/supported_releases"

# tools/supported_releases.rb: the oldest openrpms release the gem supports is named once, in the README, and CI's
# oldest-release gate reads it from there (rpms-rpc#724).
class SupportedReleasesTest < Minitest::Test
  S = SupportedReleases
  SENTENCE = "The oldest openrpms release this version supports is `%s`; CI runs the gates against it as well."

  def test_the_readme_names_one_yottadb_release
    tag = S.oldest

    assert_match(/\Abcer-\d+\.\d+-\d{8}-[0-9a-f]{7,40}-ydb\z/, tag)
  end

  def test_none_or_two_names_fail
    assert_raises(S::Error) { S.oldest("No such sentence here.\n") }

    two = [ format(SENTENCE, "bcer-9.0-20261124-60d39b6-ydb"), format(SENTENCE, "bcer-9.0-20261203-78e84d9-ydb") ].join("\n")
    error = assert_raises(S::Error) { S.oldest(two) }
    assert_match(/names the oldest supported openrpms release 2 times/, error.message)
  end

  def test_an_iris_or_malformed_tag_fails
    assert_raises(S::Error) { S.oldest(format(SENTENCE, "bcer-9.0-20261202-90ad744-iris")) }
    assert_raises(S::Error) { S.oldest(format(SENTENCE, "v0.5.0")) }
  end
end
