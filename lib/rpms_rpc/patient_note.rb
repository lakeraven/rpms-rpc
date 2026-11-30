# frozen_string_literal: true

require_relative "mappings"

module RpmsRpc
  # Whose note a TIU DOCUMENT is, for the reads that name a note by its IEN
  # alone: ProgressNote.fetch_text (TIU GET RECORD TEXT), the note editor's
  # ProgressNote reads (TIU GET DOCUMENT TITLE, TIU GET REQUEST, ORWTIU
  # CHKTXT, TIU AUTHORIZATION, TIU ID CAN ATTACH, TIU ID CAN RECEIVE),
  # ESignature.which_action (TIU WHICH SIGNATURE ACTION) and ClinicalEvent's
  # ORWPCE reads (rpms-rpc#531, rpms-rpc#919).
  module PatientNote
    module_function

    # The note's DFN, or nil when the reply does not prove one. TIU GET
    # ALERT INFO (GETALRT^TIUSRVR, TIUSRVR.m:67-84; DataMapper
    # :tiu_note_patient) answers TIUDA^DFN^ORTAB, or -1. Proof is the first
    # line naming this note (piece 1, compared as an integer) and a positive
    # integer DFN (piece 2). Sent under OR CPRS GUI CHART, the only option
    # that registers it, with the caller's context restored; a broker error
    # propagates.
    def owner(note_ien)
      mapping = DataMapper.tiu_note_patient
      note, patient, = first_line(reply(mapping, note_ien)).to_s.split("^", -1)
      return nil unless digits(note)&.to_i == digits(note_ien)&.to_i
      return nil unless digits(patient)&.to_i&.positive?

      patient.to_i
    end

    # Whether the note is the DFN's, as owner proves it.
    def patients?(dfn, note_ien)
      dfn_digits = digits(dfn)
      !dfn_digits.nil? && owner(note_ien) == dfn_digits.to_i
    end

    def reply(mapping, note_ien)
      client = RpmsRpc.client
      mapping.in_context(client) do
        if client.respond_to?(:call_rpc_lines)
          client.call_rpc_lines(mapping.rpc_name, note_ien)
        else
          client.call_rpc(mapping.rpc_name, note_ien)
        end
      end
    end

    def first_line(reply)
      line = reply.is_a?(Array) ? reply.first : reply.to_s.split(/\r\n|\r|\n/).first
      line.nil? ? nil : DataMapper.strip_recordset_separators(line.to_s)
    end

    def digits(value)
      text = value.is_a?(Integer) ? value.to_s : value
      text if text.is_a?(String) && text.match?(/\A\d+\z/)
    end
  end
end
