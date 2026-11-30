# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/chief_complaint"
require "rpms_rpc/api/encounter"
require "rpms_rpc/api/exam_component"
require "rpms_rpc/api/health_factor"
require "rpms_rpc/api/patient_education"
require "rpms_rpc/api/pov"
require "rpms_rpc/api/procedure"
require_relative "../captured_replies"

# The PCC V-file reads VueCentric's encounter components make, on the replies
# the demo image sent as the provider (test/fixtures/captured_replies/
# pcc-vfile-reads.yml, recorded as flows), replayed through CiaClient's own
# reads. The round trips, each checked against its V file, are
# test/live/pcc_vfile_reads_live_test.rb, order_visit_posting_reads_live_test.rb,
# procedure_live_test.rb, encounter_visits_live_test.rb and
# chief_complaint_live_test.rb.
class PccVfileCapturedReadsTest < Minitest::Test
  SLUG = "pcc-vfile-reads"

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

  def only(list)
    assert_equal 1, list.size, list.inspect
    list.first
  end

  def test_the_patients_recent_purposes_of_visit
    povs = replay("pov_recent") { RpmsRpc::Pov.for_patient(4) }

    assert_equal 8, povs.size
    assert_equal({ visit_date: "09/02/2026", facility: "DEMO IHS CLINIC", icd_code: "J20.9", icd_name: "Acute bronchitis, unspecified",
                   narrative: "Acute bronchitis | ", ien: "4", visit_ien: "4", onset_date: nil, snomed_ct: "10509002" }, povs[6])
  end

  def test_a_visits_purpose_of_visit_reads_the_detailed_row
    pov = only(replay("pov_visit") { RpmsRpc::Pov.for_visit(4, 4) })

    assert_equal [ 4, "J20.9", "Acute bronchitis | ", "PRIMARY", "MANAGER,SYSTEM", 4, true, "Acute bronchitis", "3", 509_328 ],
                 pov.values_at(:ien, :icd_code, :narrative, :primary_or_secondary, :provider_name, :visit_ien, :visit_locked,
                               :snomed_description, :problem_ien, :icd_ien)
    assert_equal Date.new(2026, 9, 2), pov[:visit_date]
  end

  def test_exams_list_each_exam_and_no_refusal
    read = replay("exams") { RpmsRpc::ExamComponent.for_patient(4) }

    assert_equal [ "FOOT INSPECTION", "DEPRESSION SCREENING" ], read[:exams].map { |e| e[:exam] }
    assert_equal [ "NORMAL/NEGATIVE", 28, 1, 4, 4, 7819, true ],
                 read[:exams].first.values_at(:result, :exam_ien, :ien, :visit_ien, :provider_ien, :location_ien, :visit_locked)
    assert_empty read[:refusals]
  end

  def test_education_reads_each_topic_with_its_visit_and_readiness
    topics = replay("education") { RpmsRpc::PatientEducation.for_patient(4) }

    assert_equal [ "IMMUNIZATIONS-LITERATURE", "ANEMIA-COMPLICATIONS", "Acute bronchitis-EXERCISE", "ACNE-ANATOMY AND PHYSIOLOGY" ],
                 topics.map { |t| t[:topic] }
    assert_equal [ 2, 2, 6412, "FAIR", "Individual", "5", "DISTRACTION" ],
                 topics[2].values_at(:ien, :visit_ien, :topic_ien, :level, :group_or_individual, :minutes, :readiness_to_learn)
    assert_equal Date.new(2026, 9, 3), topics[2][:entered_date]
  end

  def test_education_linked_to_a_problem_on_the_visit
    linked = replay("education_problem_linked") { RpmsRpc::PatientEducation.problem_linked(4, 2) }

    assert_equal [ { problem_ien: 3, topic: "Acute bronchitis-EXERCISE", documented_on: Date.new(2026, 9, 3), provider_duz: 4,
                     provider: "MANAGER,SYSTEM", ien: 2, code: "Acute bronchitis", subtopic: "EXERCISE", level: "FAIR", minutes: 5,
                     readiness_to_learn: "DISTRACTION", mnemonic: nil } ], linked
  end

  def test_health_factors_name_the_category_and_factor
    factor = only(replay("health_factors") { RpmsRpc::HealthFactor.for_patient(4) })

    assert_equal [ "ACTIVITY LEVEL", "ACTIVE", 2, 1, 84, true ], factor.values_at(:category, :factor, :visit_ien, :ien, :factor_ien, :visit_locked)
    assert_equal [ Date.new(2026, 8, 26), Date.new(2026, 9, 2) ], factor.values_at(:visit_date, :event_date)
  end

  def test_procedures_name_the_cpt_and_provider
    procedures = replay("procedures") { RpmsRpc::Procedure.for_patient(4) }

    assert_equal 7, procedures.size
    assert_equal({ date: Date.new(2026, 10, 16), facility: "DEMO IHS CLINIC", cpt_code: "J1670", cpt_name: "Tetanus immune globulin inj",
                   name: "Tetanus immune globulin inj", diagnosis: nil, modifier_1: nil, modifier_2: nil, ien: "3", visit_ien: "7",
                   quantity: 1, provider: "PROFILE,MD" }, procedures[2])
  end

  def test_activity_time_of_a_visit_and_provider
    assert_equal({ ien: 1, activity_minutes: 30, travel_minutes: 30 }, replay("activity_time") { RpmsRpc::Encounter.activity_time(4, 4, 4) })
  end

  def test_a_visits_chief_complaint_names_its_author
    visit = CapturedReplies.flow_calls(SLUG, "chief_complaint").first.last.first
    complaint = only(replay("chief_complaint") { RpmsRpc::ChiefComplaint.for_visit(99_902, visit) })

    assert_equal({ ien: 2, author_duz: 206, author_name: "PROFILE,MD", text: "1.) Patient complains of ;Cough for 3 days" }, complaint)
  end

  # Each visit read sends the visit alone, so it reads the visit's patient
  # first (BEHOENCX GETVISIT) and answers nil, sending nothing more, for a
  # visit that is not the requested patient's (rpms-rpc#919). Visits 2 and 4
  # are DFN 4's; the visit setup opened is DFN 99902's.
  def test_each_visit_read_answers_only_the_requested_patients_visit
    visit = CapturedReplies.flow_calls(SLUG, "chief_complaint_another_patients").first.last.first
    {
      "pov_visit_another_patients" => -> { RpmsRpc::Pov.for_visit(99_902, 4) },
      "education_problem_linked_another_patients" => -> { RpmsRpc::PatientEducation.problem_linked(99_902, 2) },
      "activity_time_another_patients" => -> { RpmsRpc::Encounter.activity_time(99_902, 4, 4) },
      "chief_complaint_another_patients" => -> { RpmsRpc::ChiefComplaint.for_visit(4, visit) }
    }.each do |flow, read|
      assert_nil replay(flow, &read), flow
      assert_equal [ "BEHOENCX GETVISIT" ], CapturedReplies.flow_calls(SLUG, flow).map(&:first), flow
    end
  end
end
