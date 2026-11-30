# frozen_string_literal: true

require "set"
require "rpms_rpc/api/clinical_event"
require "rpms_rpc/api/e_signature"
require "rpms_rpc/api/progress_note"

# The note reads that take the patient (rpms-rpc#919), recorded as flows as the
# provider test role: ProgressNote.fetch_text and authorize, ESignature.which_action and
# ClinicalEvent.note_visit_string each ask whose note it is first (TIU GET
# ALERT INFO) and read only a note of the patient asked about. Setup files an
# unsigned note with text on the seed patient DFN 4 (title 248, visit 4), as
# e-signature.rb does; note 5 is the seed's telephone note on DFN 4, which
# PROFILE,MD is asked to cosign and whose visit string is read. Each
# *_another_patients flow asks for DFN 4's note as DEMO,PATIENT TWO (DFN
# 99902).
#
# ClinicalEvent asks the client which RPCs the server serves before its
# reads. Setup asks the build (CiaClient#served_rpcs) on the default session,
# and the flows answer with that, so they record only the reads themselves.
NOTE_STATE = {}
NOTE_READS_SERVED_ASKED = [ "ORWPCE NOTEVSTR", "TIU GET ALERT INFO" ].freeze

def note_reads_on_the_build
  served = NOTE_STATE.fetch(:served)
  RpmsRpc.client.define_singleton_method(:served_rpcs) { |names| names.to_set & served }
  yield
end

def note_reads_note = NOTE_STATE.fetch(:note)

CAPTURE = {
  rpc: "TIU GET ALERT INFO", entry_point: "GETALRT^TIUSRVR",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair; DUZ 206)",
  access: "PMD123", verify: "PMD123!!",
  setup: lambda { |client|
    raw = client.call_rpc_raw("TIU CREATE RECORD", "4", "248", "", "", "4").b
    note = raw.byteslice(2..).to_i
    raise "TIU CREATE RECORD made no note: #{raw.inspect}" unless note.positive?

    text = RpmsRpc::ProgressNote.send(:text_list, "S: cough\nO: afebrile", RpmsRpc::ProgressNote::WRAP_WIDTH)
    ack = client.call_rpc_raw("TIU SET DOCUMENT TEXT", note.to_s, text).b
    raise "TIU SET DOCUMENT TEXT refused: #{ack.inspect}" unless ack.getbyte(1).zero?

    served = client.served_rpcs(NOTE_READS_SERVED_ASKED).to_set
    raise "the build does not serve #{NOTE_READS_SERVED_ASKED - served.to_a}" unless served.size == NOTE_READS_SERVED_ASKED.size

    NOTE_STATE.merge!(note: note.to_s, served: served)
    { note: note.to_s }
  },
  note: "Run on a throwaway container. Setup files one unsigned note with synthetic text on DFN 4 " \
        "(TIU CREATE RECORD, TIU SET DOCUMENT TEXT); every flow is a read.",
  flows: {
    "fetch_text" => { about: "ProgressNote.fetch_text(4, <the note setup filed>)",
                      run: -> { RpmsRpc::ProgressNote.fetch_text(4, note_reads_note) } },
    "fetch_text_another_patients" => { about: "ProgressNote.fetch_text(99902, <DFN 4's note>)",
                                       run: -> { RpmsRpc::ProgressNote.fetch_text(99_902, note_reads_note) } },
    "authorize_unsigned" => { about: "ProgressNote.authorize(4, <the note setup filed>): its author asks to edit it",
                              run: -> { RpmsRpc::ProgressNote.authorize(4, note_reads_note) } },
    "which_action_unsigned" => { about: "ESignature.which_action(4, <the note setup filed>, 206)",
                                 run: -> { RpmsRpc::ESignature.which_action(4, note_reads_note, 206) } },
    "which_action_cosign" => { about: "ESignature.which_action(4, 5, 206): the seed's note 5",
                               run: -> { RpmsRpc::ESignature.which_action(4, 5, 206) } },
    "which_action_another_patients" => { about: "ESignature.which_action(99902, <DFN 4's note>, 206)",
                                         run: -> { RpmsRpc::ESignature.which_action(99_902, note_reads_note, 206) } },
    "note_visit_string" => { about: "ClinicalEvent.note_visit_string(5, 4): the seed's note 5",
                             run: -> { note_reads_on_the_build { RpmsRpc::ClinicalEvent.note_visit_string(5, 4) } } },
    "note_visit_string_another_patients" => {
      about: "ClinicalEvent.note_visit_string(5, 99902): DFN 4's note 5",
      run: -> { note_reads_on_the_build { RpmsRpc::ClinicalEvent.note_visit_string(5, 99_902) } }
    }
  }
}.freeze
