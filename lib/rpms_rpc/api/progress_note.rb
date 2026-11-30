# frozen_string_literal: true

require_relative "../shape"
require_relative "../mappings"
require_relative "../patient_note"

module RpmsRpc
  # Symbolic API for TIU progress notes — create, list, fetch, edit, lock.
  # Signing lives in {RpmsRpc::ESignature}, not here.
  #
  # Underlying RPCs: TIU CREATE RECORD, TIU DOCUMENTS BY CONTEXT,
  # TIU GET RECORD TEXT, TIU AUTHORIZATION, TIU LOCK RECORD,
  # TIU SET DOCUMENT TEXT, TIU UNLOCK RECORD, and the note editor's title
  # reads: TIU GET DOCUMENT TITLE, TIU GET PRINT NAME, TIU IS THIS A
  # CONSULT?, TIU ISPRF, TIU REQUIRES COSIGNATURE, TIU LONG LIST OF TITLES,
  # and its signing checks: ORWTIU CHKTXT, TIU GET REQUEST, TIU ID CAN
  # ATTACH, TIU ID CAN RECEIVE, TIU PERSONAL TITLE LIST, TIU GET DOCUMENT
  # PARAMETERS, TIU ONE VISIT NOTE?, TIU WAS THIS SAVED?.
  #
  # Each call sends the actuals its routine declares (Text Integration
  # Utility/Routines in the FOIA source) and reads the reply the way the
  # routine writes it (#219). The replies are status strings, not
  # booleans: LOCK answers 0 when it HOLDS the lock.
  module ProgressNote
    extend self
    extend Shape::Declarable

    # CLASS for CONTEXT^TIUSRVLO: the TIU DOCUMENT DEFINITION (#8925.1)
    # NOTES^TIUSRVLO lists progress notes under (TIUSRVLO.m:8).
    PROGRESS_NOTES_CLASS = "3"

    # CONTEXT codes as CONTEXT^TIUSRVLO documents them (TIUSRVLO.m:19-23).
    CONTEXT_CODES = {
      all_signed: "1",            # signed, by patient
      unsigned: "2",              # unsigned, by patient and author/transcriber
      uncosigned: "3",            # uncosigned, by patient and expected cosigner
      signed_by_author: "4",      # signed, by patient and author
      signed_by_date_range: "5"   # signed, by patient and date range
    }.freeze

    # The TIUACT CANDO^TIUSRVA compares against (TIUSRVA.m:23-24).
    EDIT_RECORD = "EDIT RECORD"

    # Bytes. update_text wraps a longer line at this width unless the
    # caller passes wrap_width: (an Integer from 4 to 999). #479.
    WRAP_WIDTH = 80

    # MAKE(SUCCESS,DFN,TITLE,VDT,VLOC,VSIT,TIUX,VSTR,SUPPRESS,NOASF)
    # (TIUSRVP.m:7). The visit goes in VSIT; MAKE builds the visit string
    # and date from it (TIUSRVP.m:24-31; VSTRBLD is TIUSRVP.m:80-85), so VDT
    # and VLOC go empty. On the pinned build MAKE^TIUSRVP refuses with "0^"
    # at TIUSRVP.m:59 and :62 and sets SUCCESS=+TIUDA at TIUSRVP.m:63.
    # SUCCESS is the new IEN (TIUSRVP.m:63) or "0^message" (TIUSRVP.m:59, 62).
    # ProgressNote.create does not compare the visit's patient with DFN.
    def create(dfn, visit_ien, title_ien)
      return failure if invalid_id?(dfn) || invalid_id?(visit_ien) || invalid_id?(title_ien)

      raw = DataMapper.tiu_create_record.fetch_scalar(dfn.to_s, title_ien.to_s, "", "", visit_ien.to_s)
      success_with_ien(raw)
    end
    shape :create, resource: "progress-notes", verb: "POST", path: "/patients/{dfn}/progress-notes"

    # CONTEXT(TIUY,CLASS,CONTEXT,DFN,EARLY,LATE,PERSON,...) (TIUSRVLO.m:16).
    # PERSON narrows contexts 2-4 and defaults to the signed-on user;
    # EARLY/LATE bound context 5 (TIUSRVLO.m:25-27, 38-42). Each row's
    # author arrives as DUZ;SIGNATURE NAME;NAME (TIUSRVLO.m:195) and is
    # split into :author_duz and :author_name.
    def list(dfn, context: :all_signed, early: nil, late: nil, person: nil)
      return [] if invalid_id?(dfn)

      code = CONTEXT_CODES[context]
      raise ArgumentError, "unknown context: #{context.inspect}" if code.nil?

      params = [ PROGRESS_NOTES_CLASS, code, dfn.to_s, early.to_s, late.to_s, person.to_s ]
      params.pop while params.last.empty?
      Array(DataMapper.tiu_documents_by_context.fetch_many(*params)).map { |row| with_author(row) }
    end
    shape :list, resource: "progress-notes", verb: "GET", path: "/patients/{dfn}/progress-notes"

    # One of the patient's notes, as text: TIU GET RECORD TEXT
    # (TGET^TIUSRVR1).
    #
    #   fetch_text(dfn, note_ien) => "..."
    #
    # TIU GET RECORD TEXT takes the note alone, so fetch_text takes the
    # patient too and reads only a note of that patient (PatientNote,
    # TIU GET ALERT INFO; rpms-rpc#919). nil for a note that is not the
    # patient's, with only that read sent; nil, with nothing sent, for a
    # DFN or a note IEN that is not a positive integer.
    def fetch_text(dfn, note_ien)
      return nil unless note_ids?(dfn, note_ien)
      return nil unless PatientNote.patients?(dfn, note_ien)

      DataMapper.tiu_get_record_text.fetch_text(note_ien.to_s)
    end
    shape :fetch_text, resource: "progress-notes", verb: "GET", path: "/patients/{dfn}/progress-notes/{note_ien}/text"

    # CANDO(TIUY,TIUDA,TIUACT) (TIUSRVA.m:20): may the signed-on user take
    # +action+ on one of the patient's notes? 1 is yes (TIUSRVA.m:30);
    # "0^reason" is no (TIUSRVA.m:23, 26, 29).
    #
    #   authorize(dfn, note_ien, action: "EDIT RECORD") => true or false
    #
    # TIU AUTHORIZATION takes the note alone, so authorize takes the patient
    # too and asks only about a note of that patient (PatientNote, TIU GET
    # ALERT INFO; rpms-rpc#919): nil for a note that is not the patient's,
    # with only that read sent; false, with nothing sent, for a DFN or a note
    # IEN that is not a positive integer.
    def authorize(dfn, note_ien, action: EDIT_RECORD)
      return false unless note_ids?(dfn, note_ien)
      return nil unless PatientNote.patients?(dfn, note_ien)

      cando_allows?(note_ien, action)
    end
    shape :authorize, resource: "progress-notes", verb: "GET", path: "/patients/{dfn}/progress-notes/{note_ien}/authorize"

    # The title of one of the patient's notes, a TIU DOCUMENT DEFINITION
    # (#8925.1) IEN: TIU GET DOCUMENT TITLE (GETTITLE^TIUSRVA).
    #
    #   title_ien(dfn, note_ien) => 15
    #
    # TIU GET DOCUMENT TITLE takes the note alone, so title_ien takes the
    # patient too and reads only a note of that patient (PatientNote, TIU
    # GET ALERT INFO; rpms-rpc#919): nil for a note that is not the
    # patient's, a note not on file included, with only that read sent; nil,
    # with nothing sent, for a DFN or a note IEN that is not a positive
    # integer.
    def title_ien(dfn, note_ien)
      return nil unless note_ids?(dfn, note_ien)
      return nil unless PatientNote.patients?(dfn, note_ien)

      raw = DataMapper.tiu_document_title.fetch_scalar(note_ien.to_s).to_s
      raise Client::RpcError, "TIU GET DOCUMENT TITLE answered #{raw.inspect}, not an IEN" unless raw.match?(/\A\d+\z/)

      raw.to_i.positive? ? raw.to_i : nil
    end
    shape :title_ien, resource: "progress-notes", verb: "GET", path: "/patients/{dfn}/progress-notes/{note_ien}/title-ien"

    # The name the note editor heads a note of this title with: TIU GET
    # PRINT NAME (GETPNAME^TIUSRVP1 -> $$PNAME^TIULC1), the PRINT NAME (.03)
    # of the title, or of its parent class, else that entry's NAME in mixed
    # case. nil for a title not on file (the routine answers nothing) or an
    # IEN that is not a positive integer.
    def title_print_name(title_ien)
      return nil if invalid_id?(title_ien)

      name = DataMapper.tiu_title_print_name.fetch_scalar(title_ien.to_s).to_s.strip
      name.empty? ? nil : name
    end
    shape :title_print_name, resource: "progress-notes", verb: "GET", path: "/progress-notes/titles/{title_ien}/print-name"

    # Whether a title is a consult title, so a note of it is attached to a
    # request: TIU IS THIS A CONSULT? (ISCNSLT^TIUCNSLT). false for a title
    # not on file.
    def consult_title?(title_ien)
      return false if invalid_id?(title_ien)

      flag!("TIU IS THIS A CONSULT?", DataMapper.tiu_title_is_consult.fetch_scalar(title_ien.to_s))
    end
    shape :consult_title?, resource: "progress-notes", verb: "GET", path: "/progress-notes/consult-titles/{title_ien}"

    # Whether a title is a patient record flag title (its parent is PATIENT
    # RECORD FLAG CAT I or CAT II), so a note of it is linked to a flag: TIU
    # ISPRF (ISPRFTTL^TIUPRF2). false for a title not on file.
    def record_flag_title?(title_ien)
      return false if invalid_id?(title_ien)

      flag!("TIU ISPRF", DataMapper.tiu_title_is_record_flag.fetch_scalar(title_ien.to_s))
    end
    shape :record_flag_title?, resource: "progress-notes", verb: "GET", path: "/progress-notes/record-flag-titles/{title_ien}"

    # Whether a note of the title needs a cosigner when +user_duz+ writes it
    # today: TIU REQUIRES COSIGNATURE (REQCOS^TIUSRVA -> $$REQCOSIG^TIULP).
    # Without +user_duz+ the routine asks for the signed-on user.
    def requires_cosignature?(title_ien, user_duz: nil)
      return false if invalid_id?(title_ien) || (!user_duz.nil? && invalid_id?(user_duz))

      raw = DataMapper.tiu_requires_cosignature.fetch_scalar(title_ien.to_s, "", user_duz.to_s, "")
      flag!("TIU REQUIRES COSIGNATURE", raw)
    end
    shape :requires_cosignature?, resource: "progress-notes", verb: "GET", path: "/progress-notes/titles/{title_ien}/requires-cosignature"

    # Whether one of the patient's notes has text to sign: ORWTIU CHKTXT
    # (CHKTXT^ORWTIU -> '$$EMPTYDOC^TIULF).
    #
    #   has_text?(dfn, note_ien) => true or false
    #
    # ORWTIU CHKTXT takes the note alone, so has_text? takes the patient too
    # and asks only about a note of that patient (PatientNote, TIU GET ALERT
    # INFO; rpms-rpc#919): nil for a note that is not the patient's, a note
    # not on file included, with only that read sent; false, with nothing
    # sent, for a DFN or a note IEN that is not a positive integer.
    def has_text?(dfn, note_ien)
      return false unless note_ids?(dfn, note_ien)
      return nil unless PatientNote.patients?(dfn, note_ien)

      flag!("ORWTIU CHKTXT", DataMapper.tiu_note_has_text.fetch_scalar(note_ien.to_s))
    end
    shape :has_text?, resource: "progress-notes", verb: "GET", path: "/patients/{dfn}/progress-notes/{note_ien}/has-text"

    # The consult request one of the patient's notes answers, as its REQUEST
    # (#1405) variable pointer ("12;GMR(123,"): TIU GET REQUEST
    # (GET1405^TIUSRVR), which reads an addendum's parent. nil when the note
    # answers none (the routine's "-1^reason").
    #
    #   request_reference(dfn, note_ien) => "12;GMR(123," or nil
    #
    # TIU GET REQUEST takes the note alone, so request_reference takes the
    # patient too and reads only a note of that patient (PatientNote, TIU
    # GET ALERT INFO; rpms-rpc#919): nil for a note that is not the
    # patient's, a note not on file included, with only that read sent; nil,
    # with nothing sent, for a DFN or a note IEN that is not a positive
    # integer.
    def request_reference(dfn, note_ien)
      return nil unless note_ids?(dfn, note_ien)
      return nil unless PatientNote.patients?(dfn, note_ien)

      raw = DataMapper.tiu_note_request.fetch_scalar(note_ien.to_s).to_s
      return nil if raw.start_with?("-1^")
      raise Client::RpcError, RpmsRpc.sanitize_error("TIU GET REQUEST answered #{raw.inspect}, not a variable pointer") unless raw.match?(/\A\d+;[A-Z]+\(\d+(,\d+)*,\z/)

      raw
    end
    shape :request_reference, resource: "progress-notes", verb: "GET", path: "/patients/{dfn}/progress-notes/{note_ien}/request-reference"

    # Whether the signed-on user may attach one of the patient's notes to an
    # interdisciplinary note: TIU ID CAN ATTACH (CANATTCH^TIUSRVA). {
    # attachable: true, reason: nil }, or false with the routine's reason (a
    # CWAD or consult result title, a title meant as a parent, the user's
    # business rules).
    #
    #   interdisciplinary_attachable(dfn, note_ien) => { attachable:, reason: }
    #
    # TIU ID CAN ATTACH takes the note alone, so this takes the patient too
    # and asks only about a note of that patient (PatientNote, TIU GET ALERT
    # INFO; rpms-rpc#919): nil for a note that is not the patient's, a note
    # not on file included, with only that read sent; nil, with nothing sent,
    # for a DFN or a note IEN that is not a positive integer.
    def interdisciplinary_attachable(dfn, note_ien)
      return nil unless note_ids?(dfn, note_ien)
      return nil unless PatientNote.patients?(dfn, note_ien)

      allowed, reason = yes_or_why!("TIU ID CAN ATTACH", DataMapper.tiu_id_can_attach.fetch_scalar(note_ien.to_s))
      { attachable: allowed, reason: reason }
    end
    shape :interdisciplinary_attachable, resource: "progress-notes", verb: "GET",
                                         path: "/patients/{dfn}/progress-notes/{note_ien}/interdisciplinary-attachable"

    # Whether the signed-on user may attach an interdisciplinary entry to one
    # of the patient's notes: TIU ID CAN RECEIVE (CANRCV^TIUSRVA ->
    # $$CANDO^TIULP). { receivable: true, reason: nil }, or false with the
    # routine's reason.
    #
    #   interdisciplinary_receivable(dfn, note_ien) => { receivable:, reason: }
    #
    # TIU ID CAN RECEIVE takes the note alone, so this takes the patient too
    # and asks only about a note of that patient (PatientNote, TIU GET ALERT
    # INFO; rpms-rpc#919): nil for a note that is not the patient's, a note
    # not on file included, with only that read sent; nil, with nothing sent,
    # for a DFN or a note IEN that is not a positive integer.
    def interdisciplinary_receivable(dfn, note_ien)
      return nil unless note_ids?(dfn, note_ien)
      return nil unless PatientNote.patients?(dfn, note_ien)

      allowed, reason = yes_or_why!("TIU ID CAN RECEIVE", DataMapper.tiu_id_can_receive.fetch_scalar(note_ien.to_s))
      { receivable: allowed, reason: reason }
    end
    shape :interdisciplinary_receivable, resource: "progress-notes", verb: "GET",
                                         path: "/patients/{dfn}/progress-notes/{note_ien}/interdisciplinary-receivable"

    # The titles of a class the signed-on user may write a note under, as the
    # note editor's title list pages them: TIU LONG LIST OF TITLES
    # (LONGLIST^TIUSRVD), up to 44 [{ ien:, name: }] from the "ACL" index,
    # starting after +from+ (a name or synonym), in name order (+direction+
    # 1) or reverse (-1). +interdisciplinary+ keeps only titles that may be
    # attached to an interdisciplinary note. A synonym is listed as
    # "SYNONYM  <TITLE NAME>", with its title's IEN.
    def titles(class_ien: PROGRESS_NOTES_CLASS, from: "", direction: 1, interdisciplinary: false)
      return [] if invalid_id?(class_ien)
      raise ArgumentError, "direction must be 1 or -1, not #{direction.inspect}" unless [ 1, -1 ].include?(direction)

      DataMapper.tiu_long_list_of_titles.fetch_many!(class_ien.to_s, from.to_s, direction.to_s, interdisciplinary ? "1" : "0")
    end
    shape :titles, resource: "progress-notes", verb: "GET", path: "/progress-notes/titles"

    # A user's own short list of titles for a class, as the note editor
    # offers it above the full list: TIU PERSONAL TITLE LIST
    # (PERSLIST^TIUSRVD), in OR CPRS GUI CHART, from the user's PERSONAL
    # DOCUMENT TYPE LIST (#8925.98), keeping the titles the user may write
    # and pick. { titles: [{ ien:, name: }], default: { ien:, name: } or nil
    # }, the default being the user's preferred title ($$PERSDOC^TIULE).
    # Without +user_duz+ it reads the signed-on user's list; the routine
    # takes the user as an argument and has no default of its own.
    def personal_titles(class_ien: PROGRESS_NOTES_CLASS, user_duz: nil)
      user_duz ||= RpmsRpc.client.duz
      empty = { titles: [], default: nil }
      return empty if invalid_id?(class_ien) || !user_duz.to_s.match?(/\A[1-9]\d*\z/)

      rows = DataMapper.tiu_personal_title_list.lines!(user_duz.to_s, class_ien.to_s).map(&:to_s)
      rows.each_with_object({ titles: [], default: nil }) do |row, list|
        kind, ien, name = row.match(/\A([id])(\d+)\^(.*)\z/)&.captures
        raise Client::RpcError, RpmsRpc.sanitize_error("TIU PERSONAL TITLE LIST answered #{row.inspect}, not iTITLE^NAME or dTITLE^NAME") unless kind

        title = { ien: ien.to_i, name: name }
        kind == "i" ? list[:titles] << title : list[:default] = title
      end
    end
    shape :personal_titles, resource: "progress-notes", verb: "GET", path: "/progress-notes/personal-titles"

    # MAS verification, TIU DOCUMENT PARAMETERS .03.
    MAS_VERIFICATION = { "0" => :no, "1" => :always, "2" => :upload_only, "3" => :direct_entry_only }.freeze

    # The rules a title's notes follow, as the note editor reads them before
    # it saves or signs: TIU GET DOCUMENT PARAMETERS (DOCPARM^TIUSRVP1 ->
    # DOCPRM^TIULC1), in OR CPRS GUI CHART, the TIU DOCUMENT PARAMETERS
    # (#8925.95) of the title or of the nearest class above it that has them.
    #
    #   document_parameters(17) => { defined_on: 3, require_release: false, require_mas_verification: :upload_only,
    #                                require_author_to_sign: true, multiple_per_visit: true, ... }
    #
    # +defined_on+ is the TIU DOCUMENT DEFINITION (#8925.1) the parameters
    # are filed under; +cosignature_user_classes+ the USR CLASS (#8930) IENs
    # whose members need a cosigner. nil for a title neither it nor a class
    # above it has parameters for, a title not on file included, and, with
    # nothing sent, for an IEN that is not a positive integer.
    def document_parameters(title_ien)
      return nil if invalid_id?(title_ien) || !title_ien.to_s.match?(/\A[1-9]\d*\z/)

      zero, users = DataMapper.tiu_document_parameters.lines!("0", title_ien.to_s).map(&:to_s)
      return nil if zero.nil?

      document_parameters_row(zero, users)
    end
    shape :document_parameters, resource: "progress-notes", verb: "GET", path: "/progress-notes/titles/{title_ien}/document-parameters"

    VISIT_STRING = /\A[1-9]\d*;\d{7}(\.\d+)?;[A-Z]\z/

    # Whether a note of the title can no longer be added to the visit, as
    # the note editor asks before it creates one: TIU ONE VISIT NOTE?
    # (TIUVISIT^TIUSRVA), in OR CPRS GUI CHART. True when the title allows
    # one note per visit (its TIU DOCUMENT PARAMETERS .1, ALLOW >1 RECORDS
    # PER VISIT, is NO) and the patient already has one on the visit.
    #
    #   one_visit_note_exists?(dfn, title_ien, "3;3261130.08;A") => false
    #
    # The visit string is LOCATION;FILEMAN DATE;SERVICE CATEGORY. nil, with
    # nothing sent, for an argument that is not one, and when the routine
    # answers nothing (a build without OR*3.0*195). A reply other than 0 or
    # 1 raises Client::RpcError.
    def one_visit_note_exists?(dfn, title_ien, visit_string)
      return nil if invalid_id?(dfn) || invalid_id?(title_ien) || !visit_string.to_s.match?(VISIT_STRING)

      raw = DataMapper.tiu_one_visit_note.fetch_scalar(title_ien.to_s, dfn.to_s, visit_string.to_s)
      return nil if raw.nil?
      raise Client::RpcError, RpmsRpc.sanitize_error("TIU ONE VISIT NOTE? answered #{raw.inspect}, neither 0 nor 1") unless %w[0 1].include?(raw.to_s)

      raw.to_s == "1"
    end
    shape :one_visit_note_exists?, resource: "progress-notes", verb: "GET",
                                   path: "/patients/{dfn}/progress-notes/titles/{title_ien}/one-visit-note-exists"

    # Whether one of the patient's notes was committed, as the note editor
    # asks when it opens a note: TIU WAS THIS SAVED? (SAVED^TIUSRVP1), in OR
    # CPRS GUI CHART.
    #
    #   saved_state(dfn, note_ien) => { saved: true, reason: nil }
    #
    # "0^reason" answers saved: false with the routine's reason: the user,
    # the transcriber, the author or the expected cosigner was disconnected
    # while editing it (the "ASAVE" index of TIU DOCUMENT, #8925). Anything
    # else raises Client::RpcError.
    #
    # TIU WAS THIS SAVED? takes the note alone, so saved_state takes the
    # patient too and asks only about a note of that patient (PatientNote,
    # TIU GET ALERT INFO; rpms-rpc#919): nil for a note that is not the
    # patient's, with only that read sent; nil, with nothing sent, for a DFN
    # or a note IEN that is not a positive integer.
    def saved_state(dfn, note_ien)
      return nil unless note_ids?(dfn, note_ien)
      return nil unless PatientNote.patients?(dfn, note_ien)

      raw = DataMapper.tiu_was_saved.fetch_scalar(note_ien.to_s).to_s
      flag, reason = raw.split("^", 2)
      raise Client::RpcError, RpmsRpc.sanitize_error("TIU WAS THIS SAVED? answered #{raw.inspect}, neither 1 nor 0^reason") unless raw == "1" || (flag == "0" && !reason.to_s.empty?)

      { saved: flag == "1", reason: flag == "1" ? nil : reason }
    end
    shape :saved_state, resource: "progress-notes", verb: "GET", path: "/patients/{dfn}/progress-notes/{note_ien}/saved-state"

    # LOCK(ERR,TIUDA) (TIUSRVP.m:210): true when the lock is held (ERR=0,
    # TIUSRVP.m:211), false on "1^ Another session has this record
    # locked." (TIUSRVP.m:212).
    def lock(note_ien)
      return false if invalid_id?(note_ien)

      first_piece(DataMapper.tiu_lock_record.fetch_scalar(note_ien.to_s)) == "0"
    end
    shape :lock, resource: "progress-notes", verb: "POST", path: "/progress-notes/{note_ien}/lock"

    # SETTEXT(TIUY,TIUDA,TIUX,SUPPRESS) (TIUSRVPT.m:7) reads TIUX as a list:
    # PAGE^PAGES from TIUX("HDR") (TIUSRVPT.m:12) and the body from
    # TIUX("TEXT",n,0) (TIUSRVPT.m:18). The text goes as one page. Success
    # is the TIUDA^PAGE^PAGES acknowledgement (TIUSRVPT.m:38); failure is
    # "0^0^0^message" (TIUSRVPT.m:10, 14).
    #
    # A line longer than wrap_width bytes (default WRAP_WIDTH, 80) is cut
    # into consecutive pieces. The cut is the last space or tab whose byte
    # offset is within the width and past the leading indentation; that one
    # whitespace character is dropped. With no such break, the cut is the
    # last UTF-8 character boundary within the width and nothing is dropped.
    # Lines that fit, including blank lines, are unchanged. This changes how
    # the note is laid out in the chart.
    #
    # Rejoining the pieces with the dropped character restores the line.
    # Joined with a single space, a tab at a cut reads back as a space, and
    # a space or tab cut at the very end of a line is dropped. Non-whitespace
    # is never dropped or changed. Indentation is not repeated on continuation
    # pieces; an indent wider than the width is itself hard-cut.
    #
    # Text is coerced with to_s, then refused (nothing is sent) unless the
    # result is a String whose encoding is exactly UTF-8, US-ASCII or
    # ASCII-8BIT and whose bytes are valid UTF-8. Any other encoding is
    # refused regardless of content (a Latin-1 or Windows-1252 tag whose
    # bytes happen to be valid UTF-8 would otherwise be filed as different
    # characters), as is a to_s that returns nil or a non-String. Split and
    # wrap run on the validated UTF-8 string, so Encoding::CompatibilityError
    # cannot escape from a mismatched tag.
    #
    # A success is {success: true, raw:}: an update files no new record, so it
    # carries no :ien. A failure for a valid note IEN also carries ien:, the
    # note it was given (an Integer, as create answers it), and none of this
    # text was filed. update_text is the second call of create-then-update, so
    # whatever the reason for the failure, a host that has just created the
    # note can find and retract the empty, unsigned note by that IEN (#480).
    def update_text(note_ien, text, wrap_width: WRAP_WIDTH)
      validate_wrap_width!(wrap_width)
      return update_failure if invalid_id?(note_ien)

      written = write_text(note_ien, text, wrap_width)
      written[:success] ? written : written.merge(ien: note_ien.to_i)
    end
    shape :update_text, resource: "progress-notes", verb: "PUT", path: "/progress-notes/{note_ien}/text"

    # UNLOCK(ERR,TIUDA) (TIUSRVP.m:214-215): always ERR=0.
    def unlock(note_ien)
      return false if invalid_id?(note_ien)

      first_piece(DataMapper.tiu_unlock_record.fetch_scalar(note_ien.to_s)) == "0"
    end
    shape :unlock, resource: "progress-notes", verb: "POST", path: "/progress-notes/{note_ien}/unlock"

    private

    def write_text(note_ien, text, wrap_width)
      return update_failure if text.nil?

      utf8 = utf8_text(text)
      return utf8_failure if utf8.nil?
      return unauthorized_failure unless edit_authorized?(note_ien)

      raw = DataMapper.tiu_set_document_text.fetch_scalar(note_ien.to_s, text_list(utf8, wrap_width))
      { success: first_piece(raw) == note_ien.to_i.to_s, raw: raw }
    rescue RpmsRpc::Client::FrameTooLongError => e
      # The wire refused a value it would have mis-framed (#472); nothing was
      # sent. Wrapping runs first, so no note line over 999 bytes reaches XWB.
      # Kept for any wire that still refuses a framed value. The hash says the
      # request could not be framed and keeps the wire's message; it never
      # includes the note text. BMX does not reach this rescue: BmxClient#call_rpc
      # raises NotImplementedError for every list or Hash parameter before
      # framing, so update_text on BMX raises for every note and never returns
      # the failure hash. That BMX behaviour predates #479 and is unchanged.
      { success: false, raw: nil, error: too_long_reason(e) }
    end

    def validate_wrap_width!(wrap_width)
      return if wrap_width.is_a?(Integer) && wrap_width.between?(4, 999)

      raise ArgumentError, "wrap_width must be an Integer from 4 to 999"
    end

    # to_s first. Nil unless the result is a String whose encoding is exactly
    # UTF-8, US-ASCII or ASCII-8BIT and whose bytes are valid UTF-8. Any other
    # encoding is refused before the bytes are re-read: a Latin-1 or
    # Windows-1252 tag whose bytes happen to be valid UTF-8 would otherwise be
    # filed as different characters, and UTF-16 of ASCII force-tagged UTF-8 is
    # valid UTF-8 (embedded NULs). Accepted text is returned tagged UTF-8,
    # bytes unchanged. The note text stays out of the error.
    def utf8_text(value)
      text = value.to_s
      return nil unless text.is_a?(String)
      return nil unless [ Encoding::UTF_8, Encoding::US_ASCII, Encoding::ASCII_8BIT ].include?(text.encoding)

      utf8 = text.encoding == Encoding::UTF_8 ? text : text.dup.force_encoding(Encoding::UTF_8)
      utf8.valid_encoding? ? utf8 : nil
    end

    def utf8_failure
      { success: false, raw: nil, error: "note text is not valid UTF-8" }
    end

    # SETTEXT^TIUSRVPT has no author check (TIUSRVPT.m:7-38) and TIU LOCK
    # RECORD is no ownership check, so update_text asks CANDO^TIUSRVA first
    # (#614). Only its "1" allows the edit: "0^reason" and an empty reply
    # refuse, and nothing is sent. A broker error raises, as an error from
    # TIU SET DOCUMENT TEXT does, before anything is sent.
    def edit_authorized?(note_ien)
      cando_allows?(note_ien, EDIT_RECORD)
    end

    # TIU AUTHORIZATION's answer, true only for its "1".
    def cando_allows?(note_ien, action)
      raw = DataMapper.tiu_authorization.fetch_scalar(note_ien.to_s, action.to_s)
      first_piece(raw) == "1"
    end

    def unauthorized_failure
      { success: false, raw: nil, error: "not authorized to edit this note (TIU AUTHORIZATION, EDIT RECORD)" }
    end

    def text_lines(text)
      lines = text.to_s.split(/\r?\n/, -1)
      lines.pop if lines.length > 1 && lines.last.empty?
      lines
    end

    # Wrapping already kept each note line within the width, so this is a
    # framed request the wire still refused. The wire's own message is kept.
    # The note text is not.
    def too_long_reason(error)
      "the request could not be framed on this wire (#{error.message})"
    end

    def text_list(text, wrap_width)
      lines = text_lines(text).flat_map { |line| wrap_line(line, wrap_width) }
      lines.each_with_index.with_object({ "HDR" => "1^1" }) do |(line, i), tiux|
        tiux[[ "TEXT", i + 1, 0 ]] = line
      end
    end

    # The first piece keeps any leading spaces or tabs. A later piece is the
    # remainder, so indentation is not copied onto it. An indent wider than
    # the width is hard-cut with the line.
    def wrap_line(line, wrap_width)
      return [ line ] if line.bytesize <= wrap_width

      pieces = []
      rest = line
      while rest.bytesize > wrap_width
        break_at = soft_break_offset(rest, wrap_width)
        if break_at
          pieces << byte_slice(rest, 0, break_at)
          rest = byte_slice(rest, break_at + 1, rest.bytesize - break_at - 1)
        else
          break_at = utf8_boundary_offset(rest, wrap_width)
          pieces << byte_slice(rest, 0, break_at)
          rest = byte_slice(rest, break_at, rest.bytesize - break_at)
        end
      end
      pieces << rest unless rest.empty?
      pieces
    end

    # Last space or tab at a byte offset within the width and past the
    # leading run of spaces and tabs. Nil when the line must be hard-cut.
    # Indentation is scanned only through wrap_width + 1 bytes. A longer run
    # cannot hold a soft break inside the width (the search starts at
    # indent + 1), and scanning the whole run again on every piece is
    # quadratic. The cut is the same as a full scan.
    def soft_break_offset(line, wrap_width)
      indent = leading_indent_bytes(line, wrap_width + 1)
      return nil if indent > wrap_width

      last = nil
      index = indent + 1
      last_index = [ wrap_width, line.bytesize - 1 ].min
      while index <= last_index
        last = index if space_or_tab?(line.getbyte(index))
        index += 1
      end
      last
    end

    def leading_indent_bytes(line, limit)
      index = 0
      max = [ limit, line.bytesize ].min
      index += 1 while index < max && space_or_tab?(line.getbyte(index))
      index
    end

    def space_or_tab?(byte)
      byte == " ".ord || byte == "\t".ord
    end

    # Largest UTF-8 character boundary at or before wrap_width.
    def utf8_boundary_offset(line, wrap_width)
      used = 0
      while used < wrap_width
        size = utf8_char_size(line.getbyte(used))
        break if used + size > wrap_width

        used += size
      end
      used
    end

    def utf8_char_size(lead)
      return 1 if lead < 0x80
      return 2 if lead < 0xE0
      return 3 if lead < 0xF0

      4
    end

    def byte_slice(line, start, length)
      line.byteslice(start, length) || ""
    end

    # The #8925.95 zero node, by field (.01-.20), and the cosignature user
    # classes. Anything that is not the node raises Client::RpcError.
    def document_parameters_row(zero, users)
      p = zero.split("^", -1)
      yes = ->(i) { p[i] == "1" }
      unless p[0].match?(/\A[1-9]\d*\z/) && (users.nil? || users.match?(/\A\d+(\^\d+)*\z/)) && MAS_VERIFICATION.key?(p[2].to_s.empty? ? "0" : p[2])
        raise Client::RpcError, RpmsRpc.sanitize_error("TIU GET DOCUMENT PARAMETERS answered #{[ zero, users ].compact.inspect}, not a TIU DOCUMENT PARAMETERS node")
      end

      { defined_on: p[0].to_i, require_release: yes.(1), require_mas_verification: MAS_VERIFICATION.fetch(p[2].to_s.empty? ? "0" : p[2]),
        require_author_to_sign: yes.(3), manual_print_after_entry: yes.(7), chart_print_outside_mas: yes.(8),
        multiple_per_visit: yes.(9), suppress_dx_cpt_on_entry: yes.(13), force_exposures: yes.(14),
        ask_dx_cpt_on_all_outpatient_visits: yes.(15), alerts_on_addenda: yes.(16), order_interdisciplinary_by_title: yes.(17),
        alerts_on_new_interdisciplinary_entry: yes.(18), cosignature_alert: p[19] == "1" ? :immediately : :after_author_signs,
        cosignature_user_classes: users.to_s.split("^").map(&:to_i) }
    end

    def with_author(row)
      duz, _signature, name = row[:author].to_s.split(";", 3)
      row.merge(author_duz: duz.to_s.empty? ? nil : duz, author_name: name)
    end

    def first_piece(raw)
      raw.to_s.split("^", 2).first.to_s
    end

    # A 0-or-1 reply as a boolean. Anything else, an empty reply included,
    # raises Client::RpcError rather than reading as false.
    def flag!(rpc, raw)
      text = raw.to_s
      raise Client::RpcError, RpmsRpc.sanitize_error("#{rpc} answered #{text.inspect}, neither 0 nor 1") unless %w[0 1].include?(text)

      text == "1"
    end

    # A "1" or "0^reason" reply as [allowed, reason]. CANATTCH^TIUSRVA also
    # answers "-1^reason" (TIUSRVA.m:107), a no. Anything else raises
    # Client::RpcError.
    def yes_or_why!(rpc, raw)
      flag, reason = raw.to_s.split("^", 2)
      raise Client::RpcError, RpmsRpc.sanitize_error("#{rpc} answered #{raw.to_s.inspect}, neither 1 nor 0^reason") unless flag.to_s.match?(/\A-?\d+\z/)

      reason = reason.to_s.strip
      [ flag.to_i.positive?, reason.empty? ? nil : reason ]
    end

    def success_with_ien(raw)
      saved_ien = raw.to_s.match(/\A\d+/)&.to_s&.to_i
      {
        success: !saved_ien.nil? && saved_ien.positive?,
        ien: saved_ien,
        raw: raw
      }
    end

    def failure
      { success: false, ien: nil, raw: nil }
    end

    def update_failure
      { success: false, raw: nil }
    end

    def invalid_id?(value)
      value.nil? || value.to_s.strip.empty? || value.to_i <= 0
    end

    # Whether the DFN and the note IEN are both positive integers, as the
    # note reads that take the patient require before they send anything.
    def note_ids?(dfn, note_ien)
      [ dfn, note_ien ].all? { |id| id.to_s.match?(/\A[1-9]\d*\z/) }
    end
  end
end
