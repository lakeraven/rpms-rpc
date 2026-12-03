# frozen_string_literal: true

require_relative "live_helper"
require "rpms_rpc/api/ddr_fileman"
require "rpms_rpc/api/problem"

# Problem.details reads ORQQPL DETAIL (DETAIL^ORQQPL), in CIAV VUECENTRIC,
# on the problems the build seeds in PROBLEM (#9000011). The reply is the
# display report DETAIL builds, one text line per Y(I) (ORQQPL.m:26-59),
# not a caret row (#821). details, audit_history, comments and edit_load
# list the patient's problems first and read only one on that list (#919).
# These specs read only; they file nothing.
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
  # list does not give it, so details, audit_history, comments and edit_load
  # answer nil.
  def test_the_problem_reads_answer_only_the_problems_own_patient
    ien, dfn, = first_problem
    other = problems.map { |_, d| d }.uniq.find { |d| d != dfn && !listed?(d, ien) }
    flunk "PROBLEM (#{PROBLEM_FILE}) holds problems for one patient only" if other.nil?
    reads = {
      details: ->(patient) { RpmsRpc::Problem.details(patient, ien) },
      audit_history: ->(patient) { RpmsRpc::Problem.audit_history(patient, ien) },
      comments: ->(patient) { RpmsRpc::Problem.comments(patient, ien) },
      edit_load: ->(patient) { RpmsRpc::Problem.edit_load(patient, ien, provider_duz: client.duz, institution_ien: institution_ien) }
    }

    reads.each do |read, run|
      refute_nil run.call(dfn), "Problem.#{read}(#{dfn}, #{ien}) did not read DFN #{dfn}'s own problem"
      assert_nil run.call(other), "Problem.#{read}(#{other}, #{ien}) answered DFN #{dfn}'s problem"
    end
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

  # The facility EDLOAD^ORQQPL1 wants as GMPVAMC: the INSTITUTION (#4) the
  # build's first MEDICAL CENTER DIVISION (#40.8) points at (field .07), as
  # missing_rpc_live_test.rb reads it.
  def institution_ien
    @institution_ien ||= begin
      divisions = RpmsRpc::DdrFileman.lister(file: 40.8, fields: "@;.07I", max: 5)
      flunk "DDR LISTER on #40.8 answered nothing or with errors: #{divisions.inspect}" if divisions.nil? || divisions[:error]
      divisions[:entries].map { |e| e[:pieces][0] }.find { |v| v.to_s.match?(/\A\d+\z/) } ||
        flunk("no MEDICAL CENTER DIVISION (#40.8) points at an institution (field .07)")
    end
  end
end
