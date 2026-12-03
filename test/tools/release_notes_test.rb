# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require_relative "../../tools/release_notes"

# tools/release_notes.rb, what .github/workflows/release.yml runs on a version tag (rpms-rpc#724). The commits and
# tags are this repository's own: subjects as `git log --first-parent` prints them, and the tags it carries. The last
# two tests run the tool on the real v0.4.0 tag, which CI's full-history checkout has.
class ReleaseNotesTest < Minitest::Test
  N = ReleaseNotes
  ROOT = File.expand_path("../..", __dir__)
  TAGS = %w[
    archive/fix/289-cia-sequence-echo archive/pr-131-review bcer-9.0-20261119-f67498c-ydb
    bcer-9.0-20261202-90ad744-iris bcer-9.0-20261203-78e84d9-ydb v0.1.0 v0.4.0
  ].freeze
  COMMITS = [
    [ "f28a7d02821e858c2413efeaa3d08b0e77a61fb7",
      "The two AG registration protocols run nothing on the pinned build, so an AGG registration reaches no MPI subscriber (#419) (#1050)" ],
    [ "838b2a4d7629f4957ac66d4a3f2efed6bfe32761",
      "The read catalogue proves 12 registration reads and 19 BMX library reads as the front desk clerk on YottaDB (#957) (#1049)" ],
    [ "c39668d710fe7a9a80c6192430c86ec7446025b2",
      "rake live:ydb and live:iris run the live specs as every test role on either engine, with the script CI runs" ]
  ].freeze

  def test_the_previous_version_is_the_newest_version_tag_below_this_one
    assert_equal "v0.4.0", N.previous("v0.5.0", TAGS)
    assert_equal "v0.1.0", N.previous("v0.4.0", TAGS)
    assert_nil N.previous("v0.1.0", TAGS)
    assert_equal "v0.4.0", N.previous("v0.10.0", TAGS + %w[v0.10.0]), "versions compare as numbers, not text"
  end

  def test_a_tag_must_name_the_version_its_commit_carries
    version_rb = File.read(File.join(ROOT, "lib/rpms_rpc/version.rb"))
    version = version_rb[N::VERSION_LINE, :version]

    assert_nil N.mismatch("v#{version}", version_rb)
    assert_match(/does not match RpmsRpc::VERSION #{Regexp.escape(version)}/, N.mismatch("v0.0.1", version_rb))
    assert_match(/is not a version tag/, N.mismatch("bcer-9.0-20261203-78e84d9-ydb", version_rb))
    assert_match(/is not a version tag/, N.mismatch(version, version_rb), "the tag carries the v")
  end

  def test_the_notes_link_each_merged_pull_request_and_list_other_commits_apart
    notes = N.notes(tag: "v0.5.0", previous: "v0.4.0", commits: COMMITS)

    assert_includes notes, %(gem "rpms-rpc", github: "lakeraven/rpms-rpc", tag: "v0.5.0")
    assert_includes notes, "## Pull requests merged since v0.4.0 (2)\n"
    assert_includes notes, "- The two AG registration protocols run nothing on the pinned build, so an AGG registration reaches " \
                           "no MPI subscriber (#419) ([#1050](https://github.com/lakeraven/rpms-rpc/pull/1050))\n"
    assert_includes notes, "## Other commits on main (1)\n"
    assert_includes notes, "- rake live:ydb and live:iris run the live specs as every test role on either engine, with the script CI " \
                           "runs (https://github.com/lakeraven/rpms-rpc/commit/c39668d710fe7a9a80c6192430c86ec7446025b2)\n"
    assert_includes notes, "Every commit: https://github.com/lakeraven/rpms-rpc/compare/v0.4.0...v0.5.0\n"
    assert_operator notes.index("#1050"), :<, notes.index("#1049"), "newest first, as git log lists them"
  end

  def test_notes_github_would_refuse_fail_instead_of_being_cut
    commits = Array.new(1_000) { |i| [ "a" * 40, "#{COMMITS.first.last.delete_suffix(' (#1050)')} (##{i})" ] }

    error = assert_raises(N::Error) { N.notes(tag: "v0.5.0", previous: "v0.4.0", commits: commits) }
    assert_match(/GitHub takes at most 125000/, error.message)
  end

  def test_check_passes_on_the_real_v0_4_0_tag
    out, err, status = Open3.capture3("ruby", "tools/release_notes.rb", "check", "v0.4.0", chdir: ROOT)

    assert status.success?, err
    assert_match(/\AEXPLICIT SUCCESS: v0.4.0 is RpmsRpc::VERSION at c2947c90c4ba244a2bea47d4510ae905bd6b6ed9$/, out)
  end

  def test_notes_for_the_real_v0_4_0_tag_list_what_merged_since_v0_1_0
    out, err, status = Open3.capture3("ruby", "tools/release_notes.rb", "notes", "v0.4.0", chdir: ROOT)

    assert status.success?, err
    assert_includes out, "## Pull requests merged since v0.1.0 (142)\n"
    assert_includes out, "## Other commits on main (60)\n"
    assert_includes out, "- Release 0.4.0: the OpenAPI documents (#395) and registration through AG only (#409) " \
                         "([#411](https://github.com/lakeraven/rpms-rpc/pull/411))\n"
  end
end
