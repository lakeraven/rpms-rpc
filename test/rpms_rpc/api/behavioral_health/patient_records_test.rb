# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/behavioral_health"
%w[case_management encounters groups intake].each { |m| require "rpms_rpc/api/behavioral_health/#{m}" }
require_relative "amhg_replay"

# Each Behavioral Health read of one record answers only the requested
# patient's record (rpms-rpc#919), on the replies the demo image sent as the
# bh_provider role (test/fixtures/captured_replies/amhg-patient-binding.yml,
# recorded as flows): QUEBEC,SAGE's (DFN 990017) BH visits, treatment plan,
# suicide form, intake, PCC visit, and the case and group setup filed for her.
# Each flow asks for her record as DFN 990017; each <read>_another_patients
# flow asks for the same record as DFN 990018. The read for her answers her
# record after the binding read; the read for him answers nil (false for
# pcc_visit?) and sends only the binding read.
class BehavioralHealthPatientRecordsTest < Minitest::Test
  BH = RpmsRpc::BehavioralHealth
  SLUG = "amhg-patient-binding"
  OWN = 990_017
  OTHER = 990_018
  VISIT = "1"
  SCREENED_VISIT = "2"
  PCC_VISIT = "120"
  RECORD = "1" # her plan, complete suicide form, intake, case and group

  READS = {
    "visit_information" => ->(dfn) { BH.visit_information(dfn, VISIT) },
    "visit_activity" => ->(dfn) { BH.visit_activity(dfn, VISIT) },
    "visit_chief_complaint" => ->(dfn) { BH.visit_chief_complaint(dfn, VISIT) },
    "visit_comment_appointment" => ->(dfn) { BH.visit_comment_appointment(dfn, VISIT) },
    "visit_soap" => ->(dfn) { BH.visit_soap(dfn, VISIT) },
    "visit_screenings" => ->(dfn) { BH.visit_screenings(dfn, SCREENED_VISIT) },
    "visit_axis_ii" => ->(dfn) { BH.visit_axis_ii(dfn, VISIT) },
    "visit_axis_iii" => ->(dfn) { BH.visit_axis_iii(dfn, VISIT) },
    "visit_axis_iv" => ->(dfn) { BH.visit_axis_iv(dfn, VISIT) },
    "visit_axis_v" => ->(dfn) { BH.visit_axis_v(dfn, VISIT) },
    "visit_assessment" => ->(dfn) { BH.visit_assessment(dfn, intake_ien: RECORD) },
    "suicide_form" => ->(dfn) { BH.suicide_form(dfn, RECORD) },
    "suicide_form_contributing_factors" => ->(dfn) { BH.suicide_form_contributing_factors(dfn, RECORD) },
    "suicide_form_methods" => ->(dfn) { BH.suicide_form_methods(dfn, RECORD) },
    "suicide_form_substances" => ->(dfn) { BH.suicide_form_substances(dfn, RECORD) },
    "treatment_plan" => ->(dfn) { BH.treatment_plan(dfn, RECORD) },
    "treatment_plan_narrative" => ->(dfn) { BH.treatment_plan_narrative(dfn, RECORD) },
    "treatment_plan_participants" => ->(dfn) { BH.treatment_plan_participants(dfn, RECORD) },
    "treatment_plan_reviews" => ->(dfn) { BH.treatment_plan_reviews(dfn, RECORD) },
    "case_management" => ->(dfn) { BH::CaseManagement.case_management(dfn, RECORD) },
    "mhss_record_display" => ->(dfn) { BH::Encounters.mhss_record_display(dfn, VISIT) },
    "mhss_record_summary" => ->(dfn) { BH::Encounters.mhss_record_summary(dfn, VISIT) },
    "pcc_visit" => ->(dfn) { BH::Encounters.pcc_visit?(dfn, VISIT) },
    "pcc_visit_choices" => ->(dfn) { BH::Encounters.pcc_visit_choices(dfn, VISIT) },
    "pcc_visit_display" => ->(dfn) { BH::Encounters.pcc_visit_display(dfn, PCC_VISIT) },
    "signature_status" => ->(dfn) { BH::Encounters.signature_status(dfn, VISIT) },
    "suicide_form_other_information" => ->(dfn) { BH::Encounters.suicide_form_other_information(dfn, RECORD) },
    "tiu_document" => ->(dfn) { BH::Encounters.tiu_document(dfn, VISIT, tiu_field: 1108) },
    "tiu_field" => ->(dfn) { BH::Encounters.tiu_field(dfn, 3101, record_ien: VISIT) },
    "group_information" => ->(dfn) { BH::Groups.group_information(dfn, RECORD) },
    "group_patients" => ->(dfn) { BH::Groups.group_patients(dfn, RECORD) },
    "group_pov" => ->(dfn) { BH::Groups.group_pov(dfn, RECORD) },
    "group_cpt" => ->(dfn) { BH::Groups.group_cpt(dfn, RECORD) },
    "group_edu" => ->(dfn) { BH::Groups.group_edu(dfn, RECORD) },
    "group_soap" => ->(dfn) { BH::Groups.group_soap(dfn, RECORD) },
    "group_secondary_providers" => ->(dfn) { BH::Groups.group_secondary_providers(dfn, RECORD) }
  }.freeze

  # The read that binds each record to its patient, and nothing after it.
  BINDING_RPCS = [ "AMHG GET VISITS", "AMHG GET TREATMENT PLANS", "AMHG GET SUICIDE FORMS", "AMHG GET CASE DATES",
                   "AMHG GET INTAKE DOCUMENTS", "AMHG GET GROUP PATIENTS", "BEHOENCX GETVISIT" ].freeze

  # Her records carry no chief complaint, TIU note or other relevant information: these read blank for her.
  BLANK_ON_HER_RECORD = %w[visit_chief_complaint tiu_document suicide_form_other_information].freeze

  def teardown = RpmsRpc.reset!

  def replay(flow) = @client = AmhgReplay.flow(SLUG, flow)
  def sent = @client.calls.reject { |c| c[:rpc] == :create_context }.map { |c| [ c[:rpc], c[:params] ] }

  def test_each_read_answers_the_patients_own_record_after_its_binding_read
    READS.each do |flow, read|
      replay(flow)
      answer = read.call(OWN)

      refute_nil answer, "#{flow} for DFN #{OWN}'s own record" unless BLANK_ON_HER_RECORD.include?(flow)
      assert_equal CapturedReplies.flow_calls(SLUG, flow), sent, "#{flow}: the binding read, then the read"
      assert_includes BINDING_RPCS, sent.first.first, "#{flow} binds first"
      assert_operator sent.size, :>=, 2, "#{flow} reads the record once it is bound" unless flow == "group_patients"
    end
  end

  def test_each_read_answers_nil_for_another_patients_record_with_only_the_binding_read_sent
    READS.each do |flow, read|
      replay("#{flow}_another_patients")
      answer = read.call(OTHER)

      flow == "pcc_visit" ? assert_equal(false, answer, flow) : assert_nil(answer, "#{flow} answered DFN #{OWN}'s record for DFN #{OTHER}")
      assert_equal CapturedReplies.flow_calls(SLUG, "#{flow}_another_patients"), sent, flow
      assert sent.all? { |(rpc, _)| BINDING_RPCS.include?(rpc) }, "#{flow} sent more than its binding read: #{sent.inspect}"
    end
  end

  def test_a_dfn_or_id_that_is_not_a_positive_integer_sends_nothing
    AmhgReplay.silent
    assert_nil BH.visit_information(nil, VISIT)
    assert_nil BH.visit_information(OWN, "0")
    assert_nil BH.treatment_plan("abc", RECORD)
    assert_nil BH.visit_assessment(OWN, intake_ien: "")
    assert_nil BH::CaseManagement.case_management(OWN, -1)
    assert_nil BH::Groups.group_patients(OWN, nil)
    assert_nil BH::Encounters.pcc_visit_display(nil, PCC_VISIT)
    assert_equal false, BH::Encounters.pcc_visit?(OWN, "1.5")
    assert_nil BH::Encounters.tiu_document(OWN, VISIT, tiu_field: 1108, file: 200)
    assert_nil BH::Encounters.tiu_field(OWN, 3101, record_ien: VISIT, file: 200)
    assert_nil BH::Encounters.tiu_field("0", 3101)
    assert_empty RpmsRpc.client.calls
  end

  def test_her_records_read_as_filed
    replay("visit_information")
    info = BH.visit_information(OWN, VISIT)
    assert_equal({ ien: "14", name: "MENTAL HEALTH (PSYCHIATRY)" }, info[:clinic])
    assert_equal [ "MENTAL HEALTH", "APPOINTMENT", PCC_VISIT ], info.values_at(:program, :appointment_with, :visit)

    replay("visit_screenings")
    assert_equal [ [ "Depression", "POSITIVE" ] ], BH.visit_screenings(OWN, SCREENED_VISIT).map { |s| s.values_at(:screening_type, :result) }

    replay("treatment_plan_narrative")
    assert_equal [ "Weekly individual counseling and a daily mood log." ], BH.treatment_plan_narrative(OWN, RECORD)

    replay("suicide_form")
    assert_equal [ "DEMO-SF-1", "ATTEMPT" ], BH.suicide_form(OWN, RECORD).values_at(:local_case_number, :suicidal_behavior)

    replay("case_management")
    assert_equal({ ien: "211", name: "PROFILE,BH" }, BH::CaseManagement.case_management(OWN, RECORD)[:provider])

    replay("group_patients")
    assert_equal [ OWN.to_s ], BH::Groups.group_patients(OWN, RECORD).map { |p| p[:patient_ien] }

    replay("pcc_visit")
    assert BH::Encounters.pcc_visit?(OWN, VISIT), "her visit is linked to her PCC visit"
  end

  # An intake is listed under its own program only (INT^AMHGDINT), so the
  # binding asks each program until one lists it: hers is listed under the
  # first, and his lists none of them.
  def test_an_intake_binds_through_each_program_of_the_patients_intake_documents
    replay("visit_assessment")
    assert_equal [ "Low mood and poor sleep for two months; housing unstable." ], BH.visit_assessment(OWN, intake_ien: RECORD)
    assert_equal [ "AMHG GET INTAKE DOCUMENTS", [ "990017|MENTAL HEALTH||" ] ], sent.first

    replay("visit_assessment_another_patients")
    assert_nil BH.visit_assessment(OTHER, intake_ien: RECORD)
    assert_equal BH::PatientRecords::INTAKE_PROGRAMS.map { |p| [ "AMHG GET INTAKE DOCUMENTS", [ "990018|#{p}||" ] ] }, sent
  end

  # Each read's check and read run in one AMHGRPC scope, one bind and one
  # restore of the caller's option; a PCC visit's binding read runs under CIAV
  # VUECENTRIC, the option that registers BEHOENCX GETVISIT.
  def test_each_read_runs_under_amhgrpc_and_restores_the_callers_context
    signon = AmhgReplay::Client::SIGNON_CONTEXT
    READS.each do |flow, read|
      client = replay(flow)
      read.call(OWN)

      client.calls.reject { |c| c[:rpc] == :create_context }.each do |call|
        assert_equal call[:rpc] == "BEHOENCX GETVISIT" ? signon : "AMHGRPC", call[:context], "#{flow}: #{call[:rpc]}"
      end
      assert_equal signon, client.current_context, "#{flow} left the session on #{client.current_context.inspect}"
      assert_equal [ "AMHGRPC", signon ], client.binds, "#{flow} context binds"
    end
  end
end
