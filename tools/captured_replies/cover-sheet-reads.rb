# frozen_string_literal: true

require "rpms_rpc/api/allergy"
require "rpms_rpc/api/ddr_fileman"
require "rpms_rpc/api/lab"
require "rpms_rpc/api/medication"
require "rpms_rpc/api/patient"
require "rpms_rpc/api/patient_goal"
require "rpms_rpc/api/vital"

# The Cover Sheet's VueCentric-only reads (ADR 0011), recorded as flows as the
# provider test role on the demo image's seeded patients: DEMO,PATIENT TWO
# (DFN 99902: vitals, prescriptions, a POC glucose order, a PENICILLIN entry
# awaiting verification), DEMO,PATIENT ONE (DFN 4: a CLINICAL WARNING) and
# the synthetic patients 990003 (an active record flag) and 990044 (a goal
# setup files through the Patient Goals component's own writers). rpms-rpc#957.
COVER_GOAL_DFN = "990044"

def cover_rpc(client, name, *params) = Array(client.call_rpc(name, *params)).first.to_s

CAPTURE = {
  rpc: "BEHOVM LIST", entry_point: "LIST^BEHOVM",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  setup: lambda { |client|
    RpmsRpc.configure { |cfg| cfg.client = client }
    facility = RpmsRpc::DdrFileman.lister(file: "9000011", fields: ".06", flags: "IP", max: "1")[:entries].first[:pieces].first
    number = cover_rpc(client, "BEHOPGAP NEXTGN", COVER_GOAL_DFN, facility)
    gdat = { "1" => "GOAL^S^#{facility}^#{number}^#{client.duz}^3261116^3261216^", "2" => "TYPE^PHYSICAL ACTIVITY^NUTRITION",
             "3" => "NAME^Walk 30 minutes a day", "4" => "REASON^Blood sugar control" }
    ien = cover_rpc(client, "BEHOPGAP ADDGOAL", COVER_GOAL_DFN, gdat)
    raise "BEHOPGAP ADDGOAL answered #{ien.inspect}" unless ien.match?(/\A[1-9]\d*\z/)

    cover_rpc(client, "BEHOPGAP ADDREV", ien, "3261120", "Walked three days this week")
    RpmsRpc.reset!
    { goal: ien }
  },
  note: "Synthetic demo data; every flow is a read. Setup files one goal for DFN 990044 with BEHOPGAP NEXTGN, " \
        "ADDGOAL and ADDREV, as test/live/patient_goal_live_test.rb does.",
  flows: {
    "vitals_latest" => { about: "Vital.latest_by_type(99902)", run: -> { RpmsRpc::Vital.latest_by_type(99_902) } },
    "vitals_grid" => { about: "Vital.grid(99902)", run: -> { RpmsRpc::Vital.grid(99_902) } },
    "medication_profile" => { about: "Medication.profile(99902)", run: -> { RpmsRpc::Medication.profile(99_902) } },
    "lab_orders" => { about: "Lab.cover_sheet_orders(99902)", run: -> { RpmsRpc::Lab.cover_sheet_orders(99_902) } },
    "postings_warning" => { about: "Patient.postings(4)", run: -> { RpmsRpc::Patient.postings(4) } },
    "postings_flag" => { about: "Patient.postings(990003)", run: -> { RpmsRpc::Patient.postings(990_003) } },
    "allergies_to_sign" => { about: "Allergy.awaiting_signature(99902)", run: -> { RpmsRpc::Allergy.awaiting_signature(99_902) } },
    "goals" => { about: "PatientGoal.for_patient(990044)", run: -> { RpmsRpc::PatientGoal.for_patient(COVER_GOAL_DFN) } }
  }
}.freeze
