# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc/daily_report"

# rpms-rpc#365: the report goes to coverage/daily/ in the checkout, which git ignores.
class RpmsRpc::DailyReport::PathsTest < Minitest::Test
  ROOT = File.expand_path("../../..", __dir__)

  def test_default_path_under_the_report_dir_with_sanitized_build
    path = RpmsRpc::DailyReport.default_report_path(
      report_dir: "/tmp/daily",
      date: "2026-10-30",
      build: "bcer-9.0/weird:build-ydb"
    )

    assert_equal "/tmp/daily/2026-10-30-bcer-9.0_weird_build-ydb.md", path
  end

  def test_the_report_dir_is_coverage_daily_in_the_checkout_which_git_ignores
    dir = RpmsRpc::DailyReport.report_dir(root: ROOT)

    assert_equal File.join(ROOT, "coverage", "daily"), dir
    ignored = system("git", "-C", ROOT, "check-ignore", "-q", File.join(dir, "2026-10-30-build.md"))
    assert ignored, "coverage/daily/ must be git-ignored: a daily report is not committed"
  end
end
