# frozen_string_literal: true

require "rpms_rpc/api/progress_note"

# ProgressNote.update_text on a note filed as PROFILE,MD on the seed patient
# (DFN 4, title 248, visit 4), with NOTE_TEXT, whose second line is longer than
# the wrap width. The flow keeps the TEXT list update_text sent;
# test/rpms_rpc/api/progress_note_wrap_test.rb checks the gem still sends it.
# rpms-rpc#623.
DFN = "4"
TITLE_IEN = "248"
VISIT_IEN = "4"
# Clinical-neutral, no patient or staff names.
NOTE_TEXT = [
  "Synthetic pilot note for wire capture.",
  "This synthetic clinical-neutral sentence exists so wire capture wraps a progress-note line."
].join("\n").freeze

CAPTURE = {
  rpc: "TIU SET DOCUMENT TEXT", entry_point: "SETTEXT^TIUSRVPT",
  signed_on_as: "PROFILE,MD (PMD123, a published demo pair; DUZ 206), the note's author",
  access: "PMD123", verify: "PMD123!!",
  note: "Run on a throwaway container: the flow files one unsigned note with synthetic text; its IEN is whatever " \
        "TIU CREATE RECORD returned.",
  flows: {
    "update_text" => {
      about: "create a note, then update_text with NOTE_TEXT",
      run: lambda do
        client = RpmsRpc.client
        note = client.call_rpc_raw("TIU CREATE RECORD", DFN, TITLE_IEN, "", "", VISIT_IEN).byteslice(2..).to_i
        raise "TIU CREATE RECORD made no note" unless note.positive?

        RpmsRpc::ProgressNote.update_text(note.to_s, NOTE_TEXT)
      end
    }
  }
}.freeze
