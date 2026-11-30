# frozen_string_literal: true

require_relative "live_helper"
require_relative "wire_reads"
require "rpms_rpc/api/behavioral_health"
require "rpms_rpc/api/behavioral_health/encounters"

# The behavioral health print displays VueCentric's BH component shows, as the
# BH provider (rpms-rpc#957), each checked against the record it prints:
#
# - pcc_problem_display (AMHG GET PCC PROB DD): each of the patient's PCC
#   problems, naming the patient and the problem's diagnosis.
# - encounter_form (AMHG PRINT ENCOUNTER FORM): each of the patient's MHSS
#   records, naming the patient.
# - suicide_form_display (AMHBH SUICIDE FORM DSP): each of the patient's
#   suicide forms, its case number ending in the patient's DFN (the form
#   prints no name).
# - health_summary (AMHG GET HEALTH SUMMARY): the type asked for, by name or
#   by its HEALTH SUMMARY TYPE (#9001015) IEN, for the patient.
# - face_sheet (AMHG GET FACE SHEET): the patient's NAME (#2 .01) and chart.
#
# A record of another patient answers nil. Reads only.
class BhPrintDisplaysLiveTest < LiveSpec::Test
  include WireReads

  runs_as :bh_provider

  PATIENT = 990_017 # QUEBEC,SAGE, the patient the seed files BH records for
  OTHER = 4 # DEMO,PATIENT ONE, who has none
  RANGE = { from: "2000101", to: "5001231" }.freeze
  BH = RpmsRpc::BehavioralHealth::Encounters
  SEED_CHANGED = "the seed may have changed: is this the demo image?"

  def patient_name = @patient_name ||= entry("2", PATIENT, ".01").dig(".01", :internal)

  # Runs in a fresh session, as each test does; see the maintainer's note.
  def test_each_pcc_problem_display_names_the_patient_and_its_diagnosis
    problems = BH.pcc_problems(PATIENT)
    refute_empty problems, SEED_CHANGED
    problems.each do |p|
      lines = BH.pcc_problem_display(PATIENT, p[:ien])
      assert_match(/\ADIAGNOSIS: #{Regexp.escape(p[:dx].to_s)} +PATIENT NAME: #{Regexp.escape(patient_name)}\z/, lines.first.to_s, "problem #{p[:ien]}")
    end
    assert_nil BH.pcc_problem_display(OTHER, problems.first[:ien]), "problem #{problems.first[:ien]} is DFN #{PATIENT}'s"
  end

  def test_each_encounter_form_names_the_patient
    records = RpmsRpc::BehavioralHealth.visits(PATIENT, **RANGE)
    refute_empty records, SEED_CHANGED
    records.each do |r|
      form = BH.encounter_form(PATIENT, r[:ien])
      assert(form.any? { |l| l.include?("PCC BEHAVIORAL HEALTH ENCOUNTER RECORD") }, "record #{r[:ien]}'s heading")
      assert(form.any? { |l| l.include?(patient_name) }, "record #{r[:ien]} names #{patient_name}")
    end
    assert_nil BH.encounter_form(OTHER, records.first[:ien]), "record #{records.first[:ien]} is DFN #{PATIENT}'s"
  end

  def test_each_suicide_form_display_is_the_patients_case
    forms = RpmsRpc::BehavioralHealth.suicide_forms(PATIENT, **RANGE)
    refute_empty forms, SEED_CHANGED
    forms.each do |f|
      lines = BH.suicide_form_display(PATIENT, f[:ien])
      assert(lines.any? { |l| l.include?("Suicide Reporting Form") }, "form #{f[:ien]}'s heading")
      assert(lines.any? { |l| l.match?(/Case #: \d+#{format('%010d', PATIENT)}\b/) }, "form #{f[:ien]}'s case number ends in DFN #{PATIENT}")
    end
    assert_nil BH.suicide_form_display(OTHER, forms.first[:ien]), "form #{forms.first[:ien]} is DFN #{PATIENT}'s"
  end

  def test_the_health_summary_is_the_type_asked_for
    type = listed("9001015", ".01").find { |t| t[:pieces][0] == "ADULT REGULAR" } || flunk("no ADULT REGULAR on #9001015; #{SEED_CHANGED}")
    heading = /#{Regexp.escape(patient_name)} ##{PATIENT} +\(ADULT REGULAR SUMMARY\)/
    assert(BH.health_summary(PATIENT, type: "ADULT REGULAR").any? { |l| l.match?(heading) }, "by name")
    assert(BH.health_summary(PATIENT, type: type[:ien]).any? { |l| l.match?(heading) }, "by IEN #{type[:ien]}")
  end

  def test_the_face_sheet_names_the_patient_and_chart
    sheet = BH.face_sheet(PATIENT)
    assert(sheet.any? { |l| l.match?(/\APATIENT: #{Regexp.escape(patient_name)} +CHART #: #{PATIENT}\z/) }, "the patient line:\n#{sheet.first(10).join("\n")}")
  end
end
