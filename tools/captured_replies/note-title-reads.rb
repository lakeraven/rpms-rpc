# frozen_string_literal: true

require "rpms_rpc/api/progress_note"

# The note editor's title reads (TIU GET DOCUMENT TITLE, TIU GET PRINT NAME,
# TIU IS THIS A CONSULT?, TIU ISPRF, TIU REQUIRES COSIGNATURE, each in OR CPRS
# GUI CHART), recorded as flows as the provider test role on the demo image:
# TIU DOCUMENT 1 (a CLINICAL WARNING of DFN 4), the CARDIOLOGY CONSULT title
# (251), and a note and a title that are not on file. Reads only. rpms-rpc#957.
# title_ien takes the patient and asks whose note it is first (TIU GET ALERT
# INFO); title_of_another_patients_note asks for DFN 4's note as DEMO,PATIENT
# TWO (DFN 99902). rpms-rpc#919.
CAPTURE = {
  rpc: "TIU GET DOCUMENT TITLE", entry_point: "GETTITLE^TIUSRVA",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  note: "Synthetic demo data; every flow is a read.",
  flows: {
    "title_of_note" => { about: "ProgressNote.title_ien(4, 1)", run: -> { RpmsRpc::ProgressNote.title_ien(4, 1) } },
    "title_of_missing_note" => { about: "ProgressNote.title_ien(4, 999999)", run: -> { RpmsRpc::ProgressNote.title_ien(4, 999_999) } },
    "title_of_another_patients_note" => { about: "ProgressNote.title_ien(99902, 1): DFN 4's note",
                                          run: -> { RpmsRpc::ProgressNote.title_ien(99_902, 1) } },
    "print_name" => { about: "ProgressNote.title_print_name(251)", run: -> { RpmsRpc::ProgressNote.title_print_name(251) } },
    "print_name_missing" => { about: "ProgressNote.title_print_name(999999)", run: -> { RpmsRpc::ProgressNote.title_print_name(999_999) } },
    "consult_title" => { about: "ProgressNote.consult_title?(251)", run: -> { RpmsRpc::ProgressNote.consult_title?(251) } },
    "not_consult_title" => { about: "ProgressNote.consult_title?(15)", run: -> { RpmsRpc::ProgressNote.consult_title?(15) } },
    "record_flag_title" => { about: "ProgressNote.record_flag_title?(15)", run: -> { RpmsRpc::ProgressNote.record_flag_title?(15) } },
    "requires_cosignature" => {
      about: "ProgressNote.requires_cosignature?(251, user_duz: 206)",
      run: -> { RpmsRpc::ProgressNote.requires_cosignature?(251, user_duz: 206) }
    }
  }
}.freeze
