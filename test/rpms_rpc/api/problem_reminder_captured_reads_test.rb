# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/problem"
require "rpms_rpc/api/reminders"
require_relative "../captured_replies"

# The integrated problem list's reads and the clinical reminder reads, on the
# replies the demo image sent as the provider (test/fixtures/captured_replies/
# problem-reminder-reads.yml, recorded as flows), replayed through CiaClient's
# own reads. The round trips are test/live/problem_integrated_live_test.rb,
# pov_add_live_test.rb and consult_reminder_reads_live_test.rb.
class ProblemReminderCapturedReadsTest < Minitest::Test
  SLUG = "problem-reminder-reads"

  def teardown
    RpmsRpc.reset!
  end

  def replay(flow)
    @client = CapturedReplies::ReplayCiaClient.new(CapturedReplies.flow_script(SLUG, flow))
    RpmsRpc.configure { |cfg| cfg.client = @client }
    result = yield
    sent = @client.calls.reject { |c| c[:rpc] == :create_context }.map { |c| [ c[:rpc], c[:params] ] }
    assert_equal CapturedReplies.flow_calls(SLUG, flow), sent, "#{flow}: what the gem sent"
    result
  end

  def test_the_integrated_problem_list
    problems = replay("problems") { RpmsRpc::Problem.integrated(4) }

    assert_equal [ [ 3, "DIC-1", "EPISODIC", "J20.9", "10509002" ], [ 4, "DIC-2", "CHRONIC", "E11.9", "44054006" ],
                   [ 5, "DIC-3", "EPISODIC", "N39.0", "431309003" ], [ 6, "DIC-4", "EPISODIC", "I25.10", "443502000" ] ],
                 problems.map { |p| p.values_at(:ien, :number, :status, :icd_code, :snomed_concept) }
    assert_equal [ "Acute bronchitis | ", true, "18268014", [ "P1^2^0^0" ] ],
                 problems.first.values_at(:narrative, :used_as_pov, :snomed_description, :other)
    assert_equal "Chronic", problems[1][:default_status]
  end

  def test_the_coded_active_problems
    problems = replay("problems_coded_active") { RpmsRpc::Problem.coded_active(4) }

    assert_equal [ 4, 3, 5, 6 ], problems.map { |p| p[:ien] }
    assert_equal({ ien: 4, narrative: "Type 2 diabetes mellitus | ", snomed_ct: "44054006", icd_code: "E11.9", status: "CHRONIC",
                   eye_dx: false, diagnosed_on: nil, recorded_on: nil, resolved_on: nil, diagnosis_date_source: nil }, problems.first)
  end

  def test_one_problem_carries_its_linked_education
    problem = replay("problem_entry") { RpmsRpc::Problem.integrated_entry(4, 3) }

    assert_equal [ 3, "DIC-1", "J20.9" ], problem.values_at(:ien, :number, :icd_code)
    assert_equal [ "P1^2^0^0", "E^Acute bronchitis-EXERCISE^09/03/2026^^MANAGER,SYSTEM^2^10509002" ], problem[:other]
  end

  # integrated_entry lists the patient's problems first (ORQQPL LIST) and
  # reads only one on that list: problem 3 is DFN 4's, so for DFN 99902 it
  # answers nil, sending only the list (rpms-rpc#919).
  def test_one_problem_answers_only_for_its_own_patient
    assert_nil replay("problem_entry_another_patients") { RpmsRpc::Problem.integrated_entry(99_902, 3) }
  end

  def test_the_cover_sheet_reminders_and_their_categories
    assert_equal [ 212, 309, 123, 211, 274 ], replay("reminders_unevaluated") { RpmsRpc::Reminders.unevaluated(99_902) }

    categories = replay("reminder_categories") { RpmsRpc::Reminders.categories(99_902) }
    assert_equal [ { id: 1, kind: :category, name: "LKR DEMO PATIENT EDUCATION", parent_id: 0 },
                   { id: 2, kind: :reminder, name: "Demo Tobacco Education", parent_id: 1, reminder_ien: 369, has_dialog: false } ], categories
  end

  def test_a_reminders_education_topics_and_web_sites
    assert_equal [ { ien: 3803, name: "TO-QUIT", print_name: nil } ], replay("reminder_education") { RpmsRpc::Reminders.education_topics(369) }

    sites = replay("reminder_web") { RpmsRpc::Reminders.web_references(9) }
    assert_equal [ [ "http://www.cdc.gov/mmwr/preview/mmwrhtml/mm5351-Immunizationa1.htm", "Immunizations" ],
                   [ "http://www.ihs.gov/cio/crs/", "Clinical Reporting System" ] ], sites.map { |s| s.values_at(:url, :title) }
    assert_equal [ [] ], sites.map { |s| s[:description] }.uniq
  end
end
