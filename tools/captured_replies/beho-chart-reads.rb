# frozen_string_literal: true

require "rpms_rpc/api/allergy"
require "rpms_rpc/api/patient"
require "rpms_rpc/api/encounter"
require "rpms_rpc/api/problem"
require "rpms_rpc/api/reminders"
require "rpms_rpc/api/medication"
require "rpms_rpc/api/authentication"
require "rpms_rpc/api/practitioner"
require "rpms_rpc/api/location"
require "rpms_rpc/api/exam_component"

# The reads VueCentric's Cover Sheet components and chart context objects
# make (BEHOARCV LIST, BEHOENCV LIST, BEHOPLCV LIST, BEHORMCV
# LIST, BEHORXCV LIST, BEHOPTCX PTINFO1, BEHOUSCX USERINFO, HASKEYS and
# NEWPERS, BEHOENCX CLINLOC and ISSTOPCD, BEHOENP1 EXAMCODE and LOAD, each in
# CIAV VUECENTRIC), recorded as flows through the gem as the provider test
# role. DEMO,PATIENT TWO (DFN 99902) has a PENICILLIN allergy, a
# prescription and a pending order, three visits and vitals on visit 1;
# DEMO,PATIENT ONE (DFN 4) a BEE POLLEN allergy, problems, an address and
# phones, and visit 7 with providers, diagnoses and procedures. DFN 999999999 is a patient not on file. Reads only.
# rpms-rpc#957.
R = RpmsRpc
CAPTURE = {
  rpc: "BEHOARCV LIST", entry_point: "LIST^BEHOARCV",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair; DUZ 206)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  note: "Synthetic demo data of the release; every flow is a read.",
  flows: {
    "allergy_cover_sheet" => { about: "Allergy.cover_sheet(99902)", run: -> { R::Allergy.cover_sheet(99_902) } },
    "allergy_cover_sheet_active" => { about: "Allergy.cover_sheet(4, inactive: false)", run: -> { R::Allergy.cover_sheet(4, inactive: false) } },
    "allergy_cover_sheet_not_on_file" => { about: "Allergy.cover_sheet(999999999), a patient not on file",
                                           run: -> { R::Allergy.cover_sheet(999_999_999) } },
    "visits_cover_sheet" => { about: "Encounter.cover_sheet(99902)", run: -> { R::Encounter.cover_sheet(99_902) } },
    "visits_cover_sheet_many" => { about: "Encounter.cover_sheet(4)", run: -> { R::Encounter.cover_sheet(4) } },
    "problems_cover_sheet" => { about: "Problem.cover_sheet(4)", run: -> { R::Problem.cover_sheet(4) } },
    "problems_cover_sheet_none" => { about: "Problem.cover_sheet(999999999)", run: -> { R::Problem.cover_sheet(999_999_999) } },
    "reminders_cover_sheet" => { about: "Reminders.cover_sheet(99902)", run: -> { R::Reminders.cover_sheet(99_902) } },
    "medications_cover_sheet" => { about: "Medication.cover_sheet(99902)", run: -> { R::Medication.cover_sheet(99_902) } },
    "medications_cover_sheet_none" => { about: "Medication.cover_sheet(4)", run: -> { R::Medication.cover_sheet(4) } },
    "address_and_phones" => { about: "Patient.address_and_phones(4)", run: -> { R::Patient.address_and_phones(4) } },
    "address_and_phones_blank" => { about: "Patient.address_and_phones(99902)", run: -> { R::Patient.address_and_phones(99_902) } },
    "user_context" => { about: "Authentication.user_context, the signed-on user", run: -> { R::Authentication.user_context } },
    "user_context_other" => { about: "Authentication.user_context(12), DEMO,DOCTOR", run: -> { R::Authentication.user_context(12) } },
    "user_context_not_on_file" => { about: "Authentication.user_context(999999999)", run: -> { R::Authentication.user_context(999_999_999) } },
    "keys_held" => { about: "Authentication.keys_held(PROVIDER, ORES, XUPROGMODE, @ORWOR DISABLE ORDERING)",
                     run: -> { R::Authentication.keys_held([ "PROVIDER", "ORES", "XUPROGMODE", "@ORWOR DISABLE ORDERING" ]) } },
    "keys_held_other" => { about: "Authentication.keys_held(PROVIDER, ORES, duz: 12)",
                           run: -> { R::Authentication.keys_held(%w[PROVIDER ORES], duz: 12) } },
    "names_from" => { about: "Practitioner.names_from(\"PROF\", max: 5)", run: -> { R::Practitioner.names_from("PROF", max: 5) } },
    "names_from_key" => { about: "Practitioner.names_from(\"\", key: \"PROVIDER\", max: 5)",
                          run: -> { R::Practitioner.names_from("", key: "PROVIDER", max: 5) } },
    "clinics" => { about: "Location.clinics(\"DEMO\", max: 3)", run: -> { R::Location.clinics("DEMO", max: 3) } },
    "stop_code" => { about: "Location.stop_code?(10, \"13\"), DEMO PRIMARY CARE's", run: -> { R::Location.stop_code?(10, "13") } },
    "stop_code_other" => { about: "Location.stop_code?(10, \"28\"), DEMO IHS CLINIC's", run: -> { R::Location.stop_code?(10, "28") } },
    "result_codes" => { about: "ExamComponent.result_codes(34)", run: -> { R::ExamComponent.result_codes(34) } },
    "result_codes_not_on_file" => { about: "ExamComponent.result_codes(99999)", run: -> { R::ExamComponent.result_codes(99_999) } },
    "data_entry" => { about: "Encounter.data_entry(4, 7)", run: -> { R::Encounter.data_entry(4, 7) } },
    "data_entry_vitals" => { about: "Encounter.data_entry(99902, 1)", run: -> { R::Encounter.data_entry(99_902, 1) } },
    "data_entry_another_patients_visit" => { about: "Encounter.data_entry(4, 1), visit 1 is DFN 99902's",
                                             run: -> { R::Encounter.data_entry(4, 1) } }
  }
}.freeze
