# frozen_string_literal: true

require "rpms_rpc/api/progress_note"

# The note editor's signing checks and its title list (ORWTIU CHKTXT, TIU GET
# REQUEST, TIU ID CAN ATTACH, TIU ID CAN RECEIVE, TIU LONG LIST OF TITLES,
# each in OR CPRS GUI CHART), recorded as flows as the provider test role on
# the demo image: TIU DOCUMENT 1 (a CLINICAL WARNING) and 5 (a TELEPHONE
# NOTE), a note that is not on file, and the PROGRESS NOTES class's first
# page of titles, each way. Reads only. rpms-rpc#957.
CAPTURE = {
  rpc: "ORWTIU CHKTXT", entry_point: "CHKTXT^ORWTIU",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  note: "Synthetic demo data; every flow is a read.",
  flows: {
    "has_text" => { about: "ProgressNote.has_text?(1)", run: -> { RpmsRpc::ProgressNote.has_text?(1) } },
    "has_text_missing" => { about: "ProgressNote.has_text?(999999)", run: -> { RpmsRpc::ProgressNote.has_text?(999_999) } },
    "request_none" => { about: "ProgressNote.request_reference(5)", run: -> { RpmsRpc::ProgressNote.request_reference(5) } },
    "request_missing" => { about: "ProgressNote.request_reference(999999)", run: -> { RpmsRpc::ProgressNote.request_reference(999_999) } },
    "attach_cwad" => { about: "ProgressNote.interdisciplinary_attachable(1)", run: -> { RpmsRpc::ProgressNote.interdisciplinary_attachable(1) } },
    "attach_completed" => { about: "ProgressNote.interdisciplinary_attachable(5)", run: -> { RpmsRpc::ProgressNote.interdisciplinary_attachable(5) } },
    "attach_missing" => {
      about: "ProgressNote.interdisciplinary_attachable(999999)", run: -> { RpmsRpc::ProgressNote.interdisciplinary_attachable(999_999) }
    },
    "receive_completed" => { about: "ProgressNote.interdisciplinary_receivable(5)", run: -> { RpmsRpc::ProgressNote.interdisciplinary_receivable(5) } },
    "receive_missing" => {
      about: "ProgressNote.interdisciplinary_receivable(999999)", run: -> { RpmsRpc::ProgressNote.interdisciplinary_receivable(999_999) }
    },
    "titles" => { about: "ProgressNote.titles", run: -> { RpmsRpc::ProgressNote.titles } },
    "titles_backwards" => {
      about: "ProgressNote.titles(from: \"ZZZ\", direction: -1)", run: -> { RpmsRpc::ProgressNote.titles(from: "ZZZ", direction: -1) }
    }
  }
}.freeze
