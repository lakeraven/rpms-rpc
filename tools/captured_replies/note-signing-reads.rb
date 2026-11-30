# frozen_string_literal: true

require "rpms_rpc/api/progress_note"

# The note editor's signing checks and its title list (ORWTIU CHKTXT, TIU GET
# REQUEST, TIU ID CAN ATTACH, TIU ID CAN RECEIVE, TIU LONG LIST OF TITLES,
# each in OR CPRS GUI CHART), recorded as flows as the provider test role on
# the demo image: TIU DOCUMENT 1 (a CLINICAL WARNING) and 5 (a TELEPHONE
# NOTE), both of DFN 4, a note that is not on file, and the PROGRESS NOTES
# class's first page of titles, each way. Reads only. rpms-rpc#957. Each note
# read takes the patient and asks whose note it is first (TIU GET ALERT INFO);
# the *_another_patients flows ask for DFN 4's note as DEMO,PATIENT TWO (DFN
# 99902). TIU AUTHORIZATION (authorize) is asked about note 5. rpms-rpc#919.
CAPTURE = {
  rpc: "ORWTIU CHKTXT", entry_point: "CHKTXT^ORWTIU",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  note: "Synthetic demo data; every flow is a read.",
  flows: {
    "has_text" => { about: "ProgressNote.has_text?(4, 1)", run: -> { RpmsRpc::ProgressNote.has_text?(4, 1) } },
    "has_text_missing" => { about: "ProgressNote.has_text?(4, 999999)", run: -> { RpmsRpc::ProgressNote.has_text?(4, 999_999) } },
    "has_text_another_patients" => { about: "ProgressNote.has_text?(99902, 1): DFN 4's note",
                                     run: -> { RpmsRpc::ProgressNote.has_text?(99_902, 1) } },
    "request_none" => { about: "ProgressNote.request_reference(4, 5)", run: -> { RpmsRpc::ProgressNote.request_reference(4, 5) } },
    "request_missing" => { about: "ProgressNote.request_reference(4, 999999)", run: -> { RpmsRpc::ProgressNote.request_reference(4, 999_999) } },
    "request_another_patients" => { about: "ProgressNote.request_reference(99902, 5): DFN 4's note",
                                    run: -> { RpmsRpc::ProgressNote.request_reference(99_902, 5) } },
    "attach_cwad" => { about: "ProgressNote.interdisciplinary_attachable(4, 1)", run: -> { RpmsRpc::ProgressNote.interdisciplinary_attachable(4, 1) } },
    "attach_completed" => { about: "ProgressNote.interdisciplinary_attachable(4, 5)", run: -> { RpmsRpc::ProgressNote.interdisciplinary_attachable(4, 5) } },
    "attach_missing" => {
      about: "ProgressNote.interdisciplinary_attachable(4, 999999)", run: -> { RpmsRpc::ProgressNote.interdisciplinary_attachable(4, 999_999) }
    },
    "attach_another_patients" => { about: "ProgressNote.interdisciplinary_attachable(99902, 1): DFN 4's note",
                                   run: -> { RpmsRpc::ProgressNote.interdisciplinary_attachable(99_902, 1) } },
    "receive_completed" => { about: "ProgressNote.interdisciplinary_receivable(4, 5)", run: -> { RpmsRpc::ProgressNote.interdisciplinary_receivable(4, 5) } },
    "receive_missing" => {
      about: "ProgressNote.interdisciplinary_receivable(4, 999999)", run: -> { RpmsRpc::ProgressNote.interdisciplinary_receivable(4, 999_999) }
    },
    "receive_another_patients" => { about: "ProgressNote.interdisciplinary_receivable(99902, 5): DFN 4's note",
                                    run: -> { RpmsRpc::ProgressNote.interdisciplinary_receivable(99_902, 5) } },
    "authorize_completed" => { about: "ProgressNote.authorize(4, 5): EDIT RECORD on a completed note",
                               run: -> { RpmsRpc::ProgressNote.authorize(4, 5) } },
    "authorize_another_patients" => { about: "ProgressNote.authorize(99902, 5): DFN 4's note",
                                      run: -> { RpmsRpc::ProgressNote.authorize(99_902, 5) } },
    "titles" => { about: "ProgressNote.titles", run: -> { RpmsRpc::ProgressNote.titles } },
    "titles_backwards" => {
      about: "ProgressNote.titles(from: \"ZZZ\", direction: -1)", run: -> { RpmsRpc::ProgressNote.titles(from: "ZZZ", direction: -1) }
    }
  }
}.freeze
