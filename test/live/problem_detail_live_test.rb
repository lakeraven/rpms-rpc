# frozen_string_literal: true

require_relative "live_helper"
require "rpms_rpc/api/ddr_fileman"
require "rpms_rpc/api/problem"

# Problem.details reads ORQQPL DETAIL (DETAIL^ORQQPL), in CIAV VUECENTRIC,
# on the problems the build seeds in PROBLEM (#9000011). The reply is the
# display report DETAIL builds, one text line per Y(I) (ORQQPL.m:26-59),
# not a caret row (#821). details lists the patient's problems first and
# reads only one on that list (#919). These specs read only; they file
# nothing.
class ProblemDetailLiveTest < LiveSpec::Test
  runs_as :provider

  PROBLEM_FILE = "9000011"

  # The first line is NARRATIVE (DIAGNOSIS), and the labelled lines follow;
  # the Status line is ACTIVE or INACTIVE, with /ACUTE or /CHRONIC from the
  # problem's priority (ORQQPL.m:31-32).
  def test_details_is_the_problems_report_text
    ien, dfn, = first_problem
    text = RpmsRpc::Problem.details(dfn, ien)

    assert_kind_of String, text
    lines = text.split("\n")
    assert_match(/\S.* \(.*\)\z/, lines.first, "the first line is NARRATIVE (DIAGNOSIS)")
    refute_match(/\A\d+\z/, lines.first)
    [ "   Onset: ", " SC Cond: ", "Exposure: ", "Provider: ", "  Clinic: ", "Recorded: ", " Entered: ", " Updated: " ].each do |label|
      assert(lines.any? { |l| l.start_with?(label) }, "no #{label.strip} line in #{lines.inspect}")
    end
    status_line = lines.find { |l| l.start_with?("  Status: ") }
    assert_match(%r{\A  Status: (ACTIVE|INACTIVE)(/ACUTE|/CHRONIC)?\z}, status_line.to_s)
  end

  # Each patient's problem answers only for that patient: another patient's
  # list does not give it, so details answers nil.
  def test_details_answers_only_the_problems_own_patient
    ien, dfn, = first_problem
    other = problems.map { |_, d| d }.uniq.find { |d| d != dfn && !listed?(d, ien) }
    flunk "PROBLEM (#{PROBLEM_FILE}) holds problems for one patient only" if other.nil?

    refute_nil RpmsRpc::Problem.details(dfn, ien)
    assert_nil RpmsRpc::Problem.details(other, ien), "Problem.details(#{other}, #{ien}) answered DFN #{dfn}'s problem"
  end

  # A problem not on file is on no patient's list, so details answers nil.
  def test_details_of_a_problem_not_on_file_is_nil
    ien, dfn, = first_problem
    unknown = problems.map { |i, _| i.to_i }.max + 1
    assert_nil RpmsRpc::Problem.details(dfn, unknown)
    refute_nil ien
  end

  private

  # [[IEN, DFN]] of every problem in #9000011.
  def problems
    @problems ||= begin
      listed = RpmsRpc::DdrFileman.lister(file: PROBLEM_FILE, fields: "@;.02", flags: "IP")
      flunk "DDR LISTER on PROBLEM (#{PROBLEM_FILE}) gave no reply" if listed.nil? || listed[:error]

      listed[:entries].map { |e| [ e[:ien], e[:pieces][0].to_s ] }
    end
  end

  # The first problem on its own patient's list (ORQQPL LIST, every status).
  def first_problem
    problems.find { |ien, dfn| listed?(dfn, ien) } || flunk("no patient lists a problem of PROBLEM (#{PROBLEM_FILE}) on this build")
  end

  def listed?(dfn, ien) = RpmsRpc::Problem.for_patient(dfn).any? { |row| row[:ien].to_s == ien.to_s }
end
