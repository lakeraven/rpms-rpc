# frozen_string_literal: true

require_relative "live_helper"
require "rpms_rpc/api/behavioral_health"
require "rpms_rpc/api/behavioral_health/reference"
require "rpms_rpc/api/behavioral_health/groups"
require "rpms_rpc/api/behavioral_health/case_management"

# The AMHG treatment-plan, suicide-form, visit-tab and group reads over the
# wire, under AMHGRPC. Each answers parsed rows, never the recordset's typed
# header read as a record: before these specs, eight of them handed the
# header back as a row whose IEN was "<seq>\x00T00010BMXIEN". Reads only.
# The visit tabs of a filed visit are read in behavioral_health_save_pov_live_test.rb,
# and each read on a record of a seeded patient in
# behavioral_health_patient_binding_live_test.rb.
class BehavioralHealthRecordsLiveTest < LiveSpec::Test
  runs_as :bh_provider
  # Behavioral health work is the BH provider's (PROFILE,BH); releases before bcer-9.0-20261124-60d39b6-ydb lack it.
  needs "AMHGRPC", tracked: "openrpms#1299"
  BH = RpmsRpc::BehavioralHealth
  DEMO_DFN = "4"
  FROM = "3000101"
  TO = "3271231"
  NOT_ON_FILE = "999999"
  HEADER = /T\d{5}|BMXIEN/

  def assert_no_header(name, rows)
    assert_kind_of Array, rows, name
    rows.each { |row| refute_match(HEADER, row.values.join("|"), "#{name}: the typed header read as a record: #{row.inspect}") }
  end

  def test_treatment_plans_and_suicide_forms_list_records_only
    plans = BH.treatment_plans(DEMO_DFN, from: FROM, to: TO)
    forms = BH.suicide_forms(DEMO_DFN, from: FROM, to: TO)
    assert_no_header(:treatment_plans, plans)
    assert_no_header(:suicide_forms, forms)
    (plans + forms).each { |row| assert_match(/\A\d+\z/, row[:ien].to_s, "a row whose IEN is not a record IEN: #{row.inspect}") }
  end

  # The build answers one row echoing an IEN not on file, with its fields
  # blank (#882); each read of one record now lists the patient's records
  # first (rpms-rpc#919), and a record not on file is on no patient's list,
  # so every read answers nil (false for pcc_visit?) before the echo is read.
  def test_every_read_of_a_record_not_on_file_answers_nil
    reads = {
      treatment_plan: BH.treatment_plan(DEMO_DFN, NOT_ON_FILE),
      treatment_plan_reviews: BH.treatment_plan_reviews(DEMO_DFN, NOT_ON_FILE),
      treatment_plan_participants: BH.treatment_plan_participants(DEMO_DFN, NOT_ON_FILE),
      treatment_plan_narrative: BH.treatment_plan_narrative(DEMO_DFN, NOT_ON_FILE),
      suicide_form: BH.suicide_form(DEMO_DFN, NOT_ON_FILE),
      suicide_form_methods: BH.suicide_form_methods(DEMO_DFN, NOT_ON_FILE),
      suicide_form_substances: BH.suicide_form_substances(DEMO_DFN, NOT_ON_FILE),
      suicide_form_contributing_factors: BH.suicide_form_contributing_factors(DEMO_DFN, NOT_ON_FILE),
      visit_information: BH.visit_information(DEMO_DFN, NOT_ON_FILE),
      visit_activity: BH.visit_activity(DEMO_DFN, NOT_ON_FILE),
      visit_axis_ii: BH.visit_axis_ii(DEMO_DFN, NOT_ON_FILE),
      visit_axis_iii: BH.visit_axis_iii(DEMO_DFN, NOT_ON_FILE),
      visit_axis_iv: BH.visit_axis_iv(DEMO_DFN, NOT_ON_FILE),
      visit_axis_v: BH.visit_axis_v(DEMO_DFN, NOT_ON_FILE),
      visit_chief_complaint: BH.visit_chief_complaint(DEMO_DFN, NOT_ON_FILE),
      visit_screenings: BH.visit_screenings(DEMO_DFN, NOT_ON_FILE),
      visit_assessment: BH.visit_assessment(DEMO_DFN, intake_ien: NOT_ON_FILE),
      case_management: BH::CaseManagement.case_management(DEMO_DFN, NOT_ON_FILE),
      group_information: BH::Groups.group_information(DEMO_DFN, NOT_ON_FILE),
      group_cpt: BH::Groups.group_cpt(DEMO_DFN, NOT_ON_FILE, dupe: "", date: ""),
      group_edu: BH::Groups.group_edu(DEMO_DFN, NOT_ON_FILE),
      group_pov: BH::Groups.group_pov(DEMO_DFN, NOT_ON_FILE, dupe: "", date: ""),
      group_secondary_providers: BH::Groups.group_secondary_providers(DEMO_DFN, NOT_ON_FILE)
    }
    reads.each { |name, answer| assert_nil answer, "#{name} of #{NOT_ON_FILE}: #{answer.inspect}" }
  end

  # CLN^AMHGTVF is a stub: RETVAL with no header, no rows and no $C(31).
  def test_clinics_is_empty_not_a_blank_record
    assert_equal [], BH::Reference.clinics
  end
end
