# frozen_string_literal: true

require_relative "live_helper"
require "rpms_rpc/api/behavioral_health"
require "rpms_rpc/api/ddr_fileman"
%w[case_management encounters groups intake].each { |m| require "rpms_rpc/api/behavioral_health/#{m}" }

# Each Behavioral Health read of one record answers only the requested
# patient's record (rpms-rpc#919). The AMHG reads take the record id alone, so
# each read takes the patient too and binds the id through the patient's own
# list (BehavioralHealth::PatientRecords), or a PCC visit through its own
# patient (PatientVisit.read), before it reads.
#
# The records are QUEBEC,SAGE's (DFN 990017), the panel patient openrpms SEEDBH
# files BH records for (openrpms#1267, #1272): her BH visits, treatment plan,
# suicide forms and intake, found through her own lists at run time. The spec
# files a case and a group for her through the BH GUI's own saves (AMHG SAVE
# CASE MANAGEMENT, AMHG SAVE GROUP DATA) and deletes them after (AMHG DELETE
# CASE MANAGEMENT, AMHG DELETE GROUP VISIT). Each read answers her record when
# asked as her, and nil (false for pcc_visit?) when the same id is asked as
# ROMEO,FINLEY (DFN 990018), who has no BH record. Remove the binding from
# PatientRecords.bound and every cross-patient assertion here fails.
class BehavioralHealthPatientBindingLiveTest < LiveSpec::Test
  runs_as :bh_provider
  # Behavioral health work is the BH provider's (PROFILE,BH); releases before bcer-9.0-20261124-60d39b6-ydb lack it.
  needs "AMHGRPC", tracked: "openrpms#1299"
  writes!

  BH = RpmsRpc::BehavioralHealth
  E = BH::Encounters
  G = BH::Groups
  PATIENT = 990_017 # QUEBEC,SAGE, the panel patient SEEDBH files BH records for
  OTHER = 990_018 # ROMEO,FINLEY, who has none
  RANGE = { from: "2000101", to: "5001231" }.freeze

  def test_each_visit_read_answers_only_the_visits_own_patient
    visit, screened = her_visits!
    pcc = gets("9002011", visit, ".16")[".16"]
    refute_empty pcc.to_s, "SEEDBH links her BH visit #{visit} to a PCC visit"

    own = {
      visit_information: BH.visit_information(PATIENT, visit),
      visit_activity: BH.visit_activity(PATIENT, visit),
      visit_axis_ii: BH.visit_axis_ii(PATIENT, visit),
      visit_axis_v: BH.visit_axis_v(PATIENT, visit),
      visit_screenings: BH.visit_screenings(PATIENT, screened),
      mhss_record_display: E.mhss_record_display(PATIENT, visit),
      mhss_record_summary: E.mhss_record_summary(PATIENT, visit),
      pcc_visit_choices: E.pcc_visit_choices(PATIENT, visit),
      pcc_visit_display: E.pcc_visit_display(PATIENT, pcc),
      signature_status: E.signature_status(PATIENT, visit),
      tiu_field: E.tiu_field(PATIENT, 3101, record_ien: visit)
    }
    own.each { |read, answer| refute_empty Array(answer), "#{read} of her own record #{visit} answered nothing" }
    assert_equal visit.to_s, own[:visit_information][:ien]
    assert E.pcc_visit?(PATIENT, visit), "her BH visit #{visit} is linked to PCC"

    {
      visit_information: -> { BH.visit_information(OTHER, visit) },
      visit_activity: -> { BH.visit_activity(OTHER, visit) },
      visit_chief_complaint: -> { BH.visit_chief_complaint(OTHER, visit) },
      visit_comment_appointment: -> { BH.visit_comment_appointment(OTHER, visit) },
      visit_soap: -> { BH.visit_soap(OTHER, visit) },
      visit_screenings: -> { BH.visit_screenings(OTHER, screened) },
      visit_axis_ii: -> { BH.visit_axis_ii(OTHER, visit) },
      visit_axis_iii: -> { BH.visit_axis_iii(OTHER, visit) },
      visit_axis_iv: -> { BH.visit_axis_iv(OTHER, visit) },
      visit_axis_v: -> { BH.visit_axis_v(OTHER, visit) },
      mhss_record_display: -> { E.mhss_record_display(OTHER, visit) },
      mhss_record_summary: -> { E.mhss_record_summary(OTHER, visit) },
      pcc_visit_choices: -> { E.pcc_visit_choices(OTHER, visit) },
      pcc_visit_display: -> { E.pcc_visit_display(OTHER, pcc) },
      signature_status: -> { E.signature_status(OTHER, visit) },
      tiu_document: -> { E.tiu_document(OTHER, visit, tiu_field: 1108) },
      tiu_field: -> { E.tiu_field(OTHER, 3101, record_ien: visit) }
    }.each { |read, run| assert_nil run.call, "#{read}(#{OTHER}, ...) answered DFN #{PATIENT}'s record" }
    assert_equal false, E.pcc_visit?(OTHER, visit), "pcc_visit?(#{OTHER}, #{visit}) answered DFN #{PATIENT}'s record"
  end

  def test_plan_form_and_intake_reads_answer_only_their_own_patient
    plan = BH.treatment_plans(PATIENT, **RANGE).first&.fetch(:ien) || flunk("SEEDBH files her a treatment plan")
    form = BH.suicide_forms(PATIENT, **RANGE).find { |f| f[:complete] }&.fetch(:ien) || flunk("SEEDBH files her a complete suicide form")
    intake = BH::Intake.intake_documents(PATIENT, program: "MENTAL HEALTH", **RANGE).first&.fetch(:ien) ||
             flunk("SEEDBH files her an intake")

    refute_nil BH.treatment_plan(PATIENT, plan)
    refute_empty BH.treatment_plan_narrative(PATIENT, plan)
    refute_empty BH.treatment_plan_participants(PATIENT, plan)
    refute_empty BH.treatment_plan_reviews(PATIENT, plan)
    refute_nil BH.suicide_form(PATIENT, form)
    refute_empty BH.suicide_form_methods(PATIENT, form)
    refute_empty BH.suicide_form_substances(PATIENT, form)
    refute_empty BH.suicide_form_contributing_factors(PATIENT, form)
    refute_empty BH.visit_assessment(PATIENT, intake_ien: intake)

    {
      treatment_plan: -> { BH.treatment_plan(OTHER, plan) },
      treatment_plan_narrative: -> { BH.treatment_plan_narrative(OTHER, plan) },
      treatment_plan_participants: -> { BH.treatment_plan_participants(OTHER, plan) },
      treatment_plan_reviews: -> { BH.treatment_plan_reviews(OTHER, plan) },
      suicide_form: -> { BH.suicide_form(OTHER, form) },
      suicide_form_methods: -> { BH.suicide_form_methods(OTHER, form) },
      suicide_form_substances: -> { BH.suicide_form_substances(OTHER, form) },
      suicide_form_contributing_factors: -> { BH.suicide_form_contributing_factors(OTHER, form) },
      suicide_form_other_information: -> { E.suicide_form_other_information(OTHER, form) },
      visit_assessment: -> { BH.visit_assessment(OTHER, intake_ien: intake) }
    }.each { |read, run| assert_nil run.call, "#{read}(#{OTHER}, ...) answered DFN #{PATIENT}'s record" }
  end

  def test_case_and_group_reads_answer_only_their_own_patient
    case_ien = group = nil
    case_ien = amhg_saved!("AMHG SAVE CASE MANAGEMENT", "A||MENTAL HEALTH|#{today}|#{client.duz}||#{today}||||Synthetic live case|#{PATIENT}")
    group = save_group!
    assert_equal({ ien: client.duz.to_s, name: "PROFILE,BH" }, BH::CaseManagement.case_management(PATIENT, case_ien)&.fetch(:provider))
    assert_equal "SYNTH LIVE BINDING GROUP", G.group_information(PATIENT, group)&.fetch(:group_name)
    assert_equal [ PATIENT.to_s ], G.group_patients(PATIENT, group)&.map { |row| row[:patient_ien] }
    assert_equal [], G.group_secondary_providers(PATIENT, group), "the group's own reads answer for her"

    assert_nil BH::CaseManagement.case_management(OTHER, case_ien), "case_management(#{OTHER}, #{case_ien}) answered her case"
    {
      group_information: -> { G.group_information(OTHER, group) },
      group_patients: -> { G.group_patients(OTHER, group) },
      group_pov: -> { G.group_pov(OTHER, group) },
      group_cpt: -> { G.group_cpt(OTHER, group) },
      group_edu: -> { G.group_edu(OTHER, group) },
      group_soap: -> { G.group_soap(OTHER, group) },
      group_secondary_providers: -> { G.group_secondary_providers(OTHER, group) }
    }.each { |read, run| assert_nil run.call, "#{read}(#{OTHER}, #{group}) answered a group she alone is on" }
  ensure
    amhg_saved!("AMHG DELETE CASE MANAGEMENT", case_ien.to_s) if case_ien
    amhg_saved!("AMHG DELETE GROUP VISIT", group.to_s) if group
  end

  private

  # Her first BH visit, and one carrying a screening result.
  def her_visits!
    visits = BH.visits(PATIENT, **RANGE).map { |v| v[:ien] }.sort_by(&:to_i)
    flunk "QUEBEC,SAGE has no BH visit on this target: it is not a demo image with SEEDBH (openrpms#1267)" if visits.empty?

    [ visits.first, visits.find { |v| BH.visit_screenings(PATIENT, v).any? } || flunk("SEEDBH files her a screened BH visit") ]
  end

  # A group of one, her, on the location, community, activity, type of
  # contact and clinic of her first BH visit: the values the BH GUI files.
  def save_group!
    ref = gets("9002011", her_visits!.first, ".04;.05;.06;.07;.25")
    amhg_saved!("AMHG SAVE GROUP DATA",
                "A||#{client.duz}|MENTAL HEALTH|SYNTH LIVE BINDING GROUP|#{ref['.25']}|1|#{ref['.07']}|#{ref['.04']}|" \
                "#{today}.1|#{ref['.05']}|#{ref['.06']}|30||||||#{PATIENT}*|synthetic")
  end

  # The BH GUI's wire for an AMHG save the gem has no method for, under
  # AMHGRPC; the IEN its Result row names.
  def amhg_saved!(rpc, wire)
    reply = client.with_context(BH::CONTEXT) { client.call_rpc_global_array(rpc, wire) }.to_s
    rows = reply.split("\x00", 2).last.to_s.split("\x1f").first.to_s.split("\x1e").map { |r| r.delete_prefix("\n") }.reject(&:empty?)
    assert_match(/\A[1-9]\d*\z/, rows[1].to_s, "#{rpc} answered #{reply.inspect}")
    rows[1]
  end

  def gets(file, ien, fields)
    got = RpmsRpc::DdrFileman.gets_entry(file: file, iens: "#{ien},", fields: fields, flags: "I")
    flunk "DDR GETS #{file} #{ien} answered no record" if got.nil? || got[:error] || got[:fields].empty?
    got[:fields].transform_values { |v| v[:internal].to_s.split(";").first.to_s }
  end

  def today = @today ||= Array(client.call_rpc("ORWU DT", "NOW")).first.to_s.split(".").first
end
