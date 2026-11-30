# frozen_string_literal: true

require "rpms_rpc/api/behavioral_health"
require "rpms_rpc/api/behavioral_health/encounters"

# The behavioral health print displays VueCentric's BH component shows (AMHG
# GET PCC PROB DD, AMHG PRINT ENCOUNTER FORM, AMHBH SUICIDE FORM DSP, AMHG GET
# HEALTH SUMMARY, AMHG GET FACE SHEET, under AMHGRPC), recorded as flows as
# the BH provider test role on the demo image, for QUEBEC,SAGE (DFN 990017),
# the patient the seed files BH records for: her PCC problem 47, her MHSS
# record 1's full encounter form and her suicide form 1, each also asked for
# under DEMO,PATIENT ONE (DFN 4), whose they are not; her ADULT REGULAR
# health summary; and her face sheet. The PCC problem display runs first, as
# in a fresh session (see the maintainer's note). Reads only. rpms-rpc#957.
BH = RpmsRpc::BehavioralHealth::Encounters
CAPTURE = {
  rpc: "AMHG PRINT ENCOUNTER FORM", entry_point: "EF^AMHGR",
  signed_on_as: "PROFILE,BH (PBH123, the BH provider test role's published demo pair)",
  access: "PBH123", verify: "PBH123!!", context: "CIAV VUECENTRIC",
  note: "Synthetic demo data; every flow is a read.",
  flows: {
    "pcc_problem_display" => { about: "pcc_problem_display(990017, 47)", run: -> { BH.pcc_problem_display(990_017, 47) } },
    "pcc_problem_display_other_patient" => { about: "pcc_problem_display(4, 47), a problem of another patient",
                                             run: -> { BH.pcc_problem_display(4, 47) } },
    "encounter_form" => { about: "encounter_form(990017, 1)", run: -> { BH.encounter_form(990_017, 1) } },
    "encounter_form_other_patient" => { about: "encounter_form(4, 1), a record of another patient", run: -> { BH.encounter_form(4, 1) } },
    "suicide_form_display" => { about: "suicide_form_display(990017, 1)", run: -> { BH.suicide_form_display(990_017, 1) } },
    "suicide_form_display_other_patient" => { about: "suicide_form_display(4, 1), a form of another patient",
                                              run: -> { BH.suicide_form_display(4, 1) } },
    "health_summary" => { about: "health_summary(990017, type: \"ADULT REGULAR\")", run: -> { BH.health_summary(990_017, type: "ADULT REGULAR") } },
    "face_sheet" => { about: "face_sheet(990017)", run: -> { BH.face_sheet(990_017) } }
  }
}.freeze
