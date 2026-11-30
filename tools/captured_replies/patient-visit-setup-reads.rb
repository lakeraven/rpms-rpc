# frozen_string_literal: true

require "rpms_rpc/api/dg_patient_select"
require "rpms_rpc/api/encounter"
require "rpms_rpc/api/location"
require "rpms_rpc/api/patient"
require "rpms_rpc/api/progress_note"

# The patient and visit setup reads VueCentric makes as it opens a chart, an
# encounter or a note (ORIMO IMOLOC, DG CHK PAT/DIV MEANS TEST, ORWPCE VISIT,
# ORWCIRN FACLIST, TIU ONE VISIT NOTE?, TIU WAS THIS SAVED?, each in OR CPRS
# GUI CHART), recorded as flows as the provider test role on the demo image:
# DEMO IHS CLINIC and DEMO WARD for inpatient medications in a clinic, the
# means test of DEMO,PATIENT ONE (DFN 4), DEMO IHS CLINIC's visit types,
# DFN 4's remote facilities, whether a progress note can still be added to a
# visit at DEMO IHS CLINIC, and whether DFN 4's note 1 was saved, then the
# same note asked for under DEMO,PATIENT TWO (DFN 99902). Reads only.
# rpms-rpc#957.
VISIT = "3;3261130.08;A"
CAPTURE = {
  rpc: "ORIMO IMOLOC", entry_point: "IMOLOC^ORIMO",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  note: "Synthetic demo data; every flow is a read.",
  flows: {
    "imo_clinic" => { about: "Location.imo_authorized?(4, 3)", run: -> { RpmsRpc::Location.imo_authorized?(4, 3) } },
    "imo_ward" => { about: "Location.imo_authorized?(4, 16)", run: -> { RpmsRpc::Location.imo_authorized?(4, 16) } },
    "means_test" => { about: "DgPatientSelect.means_test_message(4)", run: -> { RpmsRpc::DgPatientSelect.means_test_message(4) } },
    "visit_types" => { about: "Encounter.visit_types(3)", run: -> { RpmsRpc::Encounter.visit_types(3) } },
    "remote_facilities" => { about: "Patient.remote_facilities(4)", run: -> { RpmsRpc::Patient.remote_facilities(4) } },
    "one_visit_note" => { about: "ProgressNote.one_visit_note_exists?(4, 3, #{VISIT})",
                          run: -> { RpmsRpc::ProgressNote.one_visit_note_exists?(4, 3, VISIT) } },
    "saved_state" => { about: "ProgressNote.saved_state(4, 1)", run: -> { RpmsRpc::ProgressNote.saved_state(4, 1) } },
    "saved_state_other_patient" => { about: "ProgressNote.saved_state(99902, 1), a note of another patient",
                                    run: -> { RpmsRpc::ProgressNote.saved_state(99_902, 1) } }
  }
}.freeze
