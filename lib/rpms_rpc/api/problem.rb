# frozen_string_literal: true

require "date"
require_relative "../shape"
require_relative "../mappings"
require_relative "../context_scope"
require_relative "../reply"
require_relative "ddr_fileman"

module RpmsRpc
  # Symbolic API for the problem list. Read via ORQQPL LIST and the other
  # ORQQPL reads below; write through IHS's BGOPROB SET / BGOPROB DEL, the
  # writes VueCentric uses on RPMS (rpms-rpc#527). Stock ORQQPL stays
  # read-only here: its writes carry none of SNOMED CT, laterality or the
  # location-scoped problem number.
  module Problem
    extend self
    extend Shape::Declarable

    # "P"-line pieces after the "P" marker for SET^BGOPROB's ARRAY param
    # (BGOPROB.m:229-233 on the pinned build; parsed in PROB^BGOPROB3:
    # SNOMED CT [2], Descriptive CT [3], Provider text [4], Mapped ICD [5],
    # Location [6], Onset [7], Status [8], Class [9], Problem # [10],
    # Priority [11]). The list locks the order so a caller's Hash key
    # insertion order can't reshuffle the payload mid-flight.
    PROB_FIELDS = %i[snomed_ct descriptive_ct description icd_code location_ien
                     onset_date status problem_class problem_number priority].freeze

    # Laterality, by the names VueCentric offers, as PROB^BGOPROB3 takes it
    # in P-line piece 13 and files it in .22 (BGOPROB3.m:128-134, :170): the
    # BSTS laterality attribute, then the qualifier. These are the three
    # pairs LATCHK^BGOVPOV1 offers (BGOVPOV1.m:220), and the qualifiers BSTS
    # SNOMED MAPPING CONV (#9002318.6) converts for "LAT" on the pinned build.
    # BGOPROB files no laterality for the unspecified qualifier (:130).
    LATERALITY = {
      "Left" => "272741003|7771000",
      "Right" => "272741003|24028007",
      "Bilateral" => "272741003|51440002"
    }.freeze

    # The pieces of a BGOPROB2 DUPCHK row, in order (DUPCHK^BGOPROB2: the
    # new-entry row at BGOPROB2.m:129, a problem on file at SETDATA :226).
    DUPLICATE_FIELDS = %i[ien snomed_ct laterality description_id narrative exact laterality_text
                          icd_codes status default_status prompts_laterality lateralized].freeze

    # The pieces of an integrated-list "P" row after its letter, in order
    # (GET^BGOPROB's header, BGOPROB.m:40-42; built at GET2^BGOPROB).
    INTEGRATED_FIELDS = %i[ien snomed_concept snomed_description number status onset narrative
                           icd_code priority problem_class pip additional_icd inpatient_dx outpatient_dx
                           used_as_pov asthma_dx needs_normal_abnormal laterality_flag laterality
                           default_status last_modified nonredisclosure diagnosed_on recorded_on
                           resolved_on diagnosis_date_source].freeze
    INTEGRATED_DATES = %i[onset diagnosed_on recorded_on resolved_on].freeze
    # 1/0 pieces: $$USED^BGOPROB1 (ever a purpose of visit) and the laterality flag.
    INTEGRATED_FLAGS = %i[used_as_pov laterality_flag].freeze

    # The option that carries BGOPROB SET / DEL and DDR GETS ENTRY DATA on
    # the pinned build (the context CIA sign-on binds).
    CONTEXT = "CIAV VUECENTRIC"
    PROBLEM_FILE = "9000011"

    # List a patient's problems. Underlying RPC: ORQQPL LIST — verified row
    # shape IEN^NARRATIVE^STATUS^ICD^ONSET^LAST MODIFIED^SC^SPEXP^... (see
    # the :problem_list mapping). An inactive-ICD row (ORQQPL.m:15-16:
    # piece 13 "#", whatever piece 4 holds) yields inactive_icd true and
    # transcribed nil; a retired code there is kept as icd_code, flagged by
    # inactive_icd (#532). On every row icd_code keeps piece 4 only when it is
    # code-shaped after surrounding whitespace is stripped (ICD-10-CM or
    # ICD-9-CM, PROBLEM_LIST_ICD_CODE_SHAPE). Anything else — any
    # $$ICDDX/^ICDCODE failure text, "-1", empty — is nil, and a code-shaped
    # value is the stripped token. Every other
    # row has inactive_icd false. "No
    # problems" comes back as the sentinel row "^No problems found."
    # (LIST^ORQQPL: ORQQPL.m:17) — no IEN, so it
    # is dropped rather than surfaced as a phantom problem. Invalid DFNs
    # short-circuit to [] without dispatching an RPC.
    #
    # Formals: LIST(ORPY,DFN,STATUS) (ORQQPL.m:3-5) — STATUS "A" active,
    # "I" inactive, "" all. STATUS is read unconditionally, so it goes over
    # the wire even when empty; a DFN-only frame died in M on it (#259).
    def for_patient(dfn)
      return [] if invalid_id?(dfn)

      DataMapper.problem_list.fetch_many(dfn.to_s, "").reject { |r| r[:ien].to_s.empty? }
    end
    shape :for_patient, resource: "problems", verb: "GET", path: "/patients/{dfn}/problems"

    # Add a problem: SET^BGOPROB with PRIEN empty. The gem sends SPEC=1, so
    # the routine files the caller's ICD (:icd_code) rather than deriving one
    # from SNOMED CT (PROB^BGOPROB3, BGOPROB3.m:94-95), and needs a location
    # (:location_ien, the INSTITUTION the problem is numbered under; -1049
    # without one, BGOPROB3.m:125). The reply is the new problem's IEN
    # (BGOPROB3.m:183) or -CODE^text.
    #
    # The new entry is read back with DDR. The build answers an IEN for an
    # ICD code it cannot resolve and files the problem with .01 = -1
    # ($$ICDDX^ICDEX answers "-1^..." and `I 'DIEN` does not catch it,
    # BGOPROB3.m:121-122), so a read-back whose .01 is not a positive
    # pointer, or whose .02 is not the patient, is a failure (:not_filed),
    # with the IEN the build gave.
    #
    # status: (add and update) is one of the names BGOPROB SET files --
    # Chronic, Inactive, Sub-acute, Episodic, Social/Environmental,
    # Routine/Admin, Admin -- or the .12 letter it files as (A, I, S, E, O,
    # R), in any case; the exact name is what is sent. Any other value,
    # including D or Deleted (Problem.delete deletes), is refused before
    # anything is sent, because BGOPROB would file it as EPISODIC (#923).
    # Omitted, nil or "" leaves the build's own default on add
    # (BGOPROB3.m:113-114); on update it keeps the status on file (#925).
    #
    # laterality: (add and update) is Left, Right or Bilateral, in any
    # case, sent as its LATERALITY pair in piece 13. Any other value is
    # refused before anything is sent. Omitted, nil or "" sends none.
    # With :snomed_ct the build also files the concept's other ICD codes
    # (SETICD^BGOPROB1, BGOPROB3.m:187).
    #
    # Returns { success:, ien:, raw: }, plus error: on a refusal.
    def add(dfn, problem)
      raise ArgumentError, "problem must be a Hash" unless problem.is_a?(Hash)
      return failure if invalid_id?(dfn)

      problem, refused = with_status_name(problem)
      return refused if refused

      problem, refused = with_laterality(problem)
      return refused if refused

      in_context { write(dfn, nil, problem) }
    end
    shape :add, resource: "problems", verb: "POST", path: "/patients/{dfn}/problems"

    # Edit a problem: SET^BGOPROB with PRIEN set. SET does not check that
    # the problem is the patient's (it only checks the patient exists,
    # BGOPROB3.m:117, and leaves .02 alone on an edit), so the gem reads the
    # problem first and sends nothing unless its .02 is this patient
    # (:not_found, :wrong_patient). The edit is read back as add's is.
    #
    # PROB^BGOPROB3 files .12 STATUS on every SET, an edit included: the
    # status sent, else the concept's default, else Episodic
    # (BGOPROB3.m:113-114, :164). So an edit that names no status sends the
    # status on file, read in the same patient check, by its name: a chronic
    # problem whose narrative is edited stays chronic (#925). A status on
    # file that BGOPROB SET cannot file back (D, or a letter outside A, I, S,
    # E, O, R) refuses the edit before anything is written, naming it.
    def update(dfn, ien, changes)
      raise ArgumentError, "changes must be a Hash" unless changes.is_a?(Hash)
      return failure if invalid_id?(dfn) || invalid_id?(ien)

      changes, refused = with_status_name(changes)
      return refused if refused

      changes, refused = with_laterality(changes)
      return refused if refused

      in_context do
        filed, refused = patients_problem(dfn, ien)
        next refused if refused

        changes, refused = with_status_on_file(changes, filed[".12"])
        refused || write(dfn, ien, changes)
      end
    end
    shape :update, resource: "problems", verb: "PUT", path: "/patients/{dfn}/problems/{ien}"

    # Logical delete via DEL^BGOPROB -> DEL^BGOPROB3: .12 STATUS "D" plus
    # 2.01-2.04 (who, when, reason, comment). Param: IEN ^ TYPE ^ REASON ^
    # COMMENT ^ PROB ID. DEL answers "" on success, and also "" for a
    # problem IEN not on file (BGOPROB3.m:18), so the gem reads the problem
    # first (:not_found, :wrong_patient; nothing sent) and reads .12 back
    # after: anything but "D" is :not_filed. A problem a visit, care plan,
    # visit instruction or OB note uses is refused by the build as -1^text
    # (CHK^BGOPROB2).
    def delete(dfn, ien, reason:)
      return failure if invalid_id?(dfn) || invalid_id?(ien)

      in_context do
        refused = refuse_unless_patients(dfn, ien)
        next refused if refused

        # Client called directly: DEL returns "" on success, which
        # fetch_scalar would collapse into nil (indistinguishable from
        # broker silence — and silence must never read as a delete).
        raw = RpmsRpc.client.call_rpc(DataMapper.problem_remove.rpc_name, "#{ien}^^#{reason}")
        next { success: false, ien: nil, raw: raw } unless DataMapper.write_accepted?(raw)

        filed = problem_fields(ien)
        next { success: true, ien: ien.to_i, raw: raw } if filed.is_a?(Hash) && filed[".12"] == "D"

        { success: false, ien: ien.to_i, raw: raw, error: :not_filed }
      end
    rescue RpmsRpc::Client::FrameTooLongError => e
      # A value the wire would mis-frame is refused before anything is sent
      # (#472); this API's contract is a failure hash, so it says why.
      failure.merge(error: e.message)
    end
    shape :delete, resource: "problems", verb: "DELETE", path: "/patients/{dfn}/problems/{ien}"

    # IHS's integrated problem list, as VueCentric's Problem List component
    # reads it: BGOPROB GET (GET^BGOPROB). Where ORQQPL LIST (for_patient)
    # answers the stock row, this carries what IHS files beside it: the
    # SNOMED CT concept and description IDs, the facility-scoped problem
    # number ("DIC-1"), the IHS status, priority, laterality, date of
    # diagnosis, and each problem's qualifiers and notes.
    #
    #   integrated(dfn, statuses: nil) => [problem, ...]
    #
    # statuses: letters of the IHS statuses wanted (A chronic, S sub-acute,
    # E episodic, O social/environmental, R routine/admin, I inactive, P
    # personal history); nil sends none, and GET^BGOPROB takes "ASEOR",
    # every active status. Deleted problems are never listed.
    #
    # A problem is a Hash of INTEGRATED_FIELDS read from its "P" row
    # (BGOPROB.m:40-42), plus qualifiers: from its "Q" rows ({ kind: S
    # severity, F finding or C clinical course, ien:, snomed_ct:, text:,
    # provider:, recorded_on: }), notes: from its "N" rows (the row's
    # pieces, BGOPROB.m:44), and other: every other row that followed it,
    # as sent (care plan entries, "P1", "A", "F"), so nothing the build
    # answered is dropped. used_as_pov and laterality_flag are booleans.
    # Dates the routine formats as MM/DD/YYYY
    # (FMTDATE^BGOUTL) are Dates; last_modified is the FileMan datetime as
    # sent. A -n^text reply raises Client::RpcError: a failed read is not
    # "no problems".
    def integrated(dfn, statuses: nil)
      return [] if invalid_id?(dfn)

      wanted = integrated_statuses(statuses)
      lines = integrated_lines(DataMapper.problem_integrated, dfn.to_s, wanted, "", "", "")
      integrated_problems(lines)
    end
    shape :integrated, resource: "problems", verb: "GET", path: "/patients/{dfn}/problems/integrated"

    # One problem of the integrated list, any status, by PROBLEM (#9000011)
    # IEN: BGOPROB1 GETONE (GETONE^BGOPROB1), the read VueCentric opens a
    # problem with. The same Hash integrated answers, or nil for a problem
    # not on file or deleted.
    #
    #   integrated_entry(dfn, ien) => problem
    #
    # One of the patient's problems only (rpms-rpc#919): it lists the
    # patient's problems first (patients_problem?) and reads only an IEN on
    # that list; nil for any other, with only the list sent.
    def integrated_entry(dfn, ien)
      return nil unless patients_problem?(dfn, ien)

      integrated_problems(integrated_lines(DataMapper.problem_integrated_one, ien.to_s, "")).first
    end
    shape :integrated_entry, resource: "problems", verb: "GET", path: "/patients/{dfn}/problems/{ien}/integrated-entry"

    # The patient's active problems that carry a SNOMED CT concept: BGOPROB1
    # EDPROB (EDPROB^BGOPROB1, EXT=1), the list VueCentric offers when a
    # problem is chosen for patient education or a care plan.
    #
    #   coded_active(dfn) => [{ ien:, narrative:, snomed_ct:, icd_code:,
    #                           status:, eye_dx:, diagnosed_on:,
    #                           recorded_on:, resolved_on:,
    #                           diagnosis_date_source: }, ...]
    #
    # status is the external IHS status (CHRONIC, EPISODIC, ...); eye_dx is
    # true when the site's BGO IPL EYE DX filter marks the concept; the
    # three dates are Dates or nil. A problem without a SNOMED CT concept is
    # not listed (EDPROB+19).
    def coded_active(dfn)
      return [] if invalid_id?(dfn)

      lines = integrated_lines(DataMapper.problem_coded_active, dfn.to_s, "1")
      DataMapper.problem_coded_active.parse_many(lines).map do |row|
        row.merge(eye_dx: row[:eye_dx] == "1",
                  diagnosed_on: external_date(row[:diagnosed_on]),
                  recorded_on: external_date(row[:recorded_on]),
                  resolved_on: external_date(row[:resolved_on]))
      end
    end
    shape :coded_active, resource: "problems", verb: "GET", path: "/patients/{dfn}/problems/coded-active"

    # Whether the patient's problem list already holds a SNOMED CT concept,
    # the check VueCentric's problem entry runs before it adds one: BGOPROB2
    # DUPCHK (DUPCHK^BGOPROB2). The build looks for the concept, and its
    # equivalent lateralized concepts, among the patient's problems that are
    # not deleted.
    #
    #   duplicate_check(dfn, "370143000", laterality: nil)
    #   => { on_file: [entry, ...], new_entry: entry or nil }
    #
    # on_file are the problems that hold it. new_entry, when the build
    # answers one, is the concept as a new problem: the description ID, ICD
    # codes and default status BSTS gives it, for the laterality sent. An
    # entry is a Hash of DUPLICATE_FIELDS: ien an Integer, icd_codes an
    # Array, exact, prompts_laterality and lateralized booleans, an empty
    # piece nil. status is the .12 letter of a problem on file.
    #
    # laterality: is a LATERALITY name, as add takes it. A SNOMED CT concept
    # that is not digits, a laterality add does not take, or an invalid DFN
    # raises ArgumentError before the wire; a -n^text reply, or no row at
    # all, raises Client::RpcError: a check that did not answer is not "not
    # on the list".
    def duplicate_check(dfn, snomed_ct, laterality: nil)
      raise ArgumentError, "dfn must be a positive integer: #{dfn.inspect}" if invalid_id?(dfn)
      raise ArgumentError, "snomed_ct must be a SNOMED CT concept ID: #{snomed_ct.inspect}" unless snomed_ct.to_s.match?(/\A[1-9]\d{5,17}\z/)

      fields, refused = with_laterality(laterality: laterality)
      raise ArgumentError, refused[:error] if refused

      mapping = DataMapper.problem_duplicate_check
      lines = integrated_lines(mapping, "#{dfn}^#{snomed_ct}^#{fields[:laterality]}^")
      raise Client::RpcError, "#{mapping.rpc_name} answered no row for #{snomed_ct}" if lines.empty?

      entries = lines.map { |line| duplicate_entry(line.split("^", -1)) }
      { on_file: entries.select { |e| e[:ien].positive? }, new_entry: entries.find { |e| e[:ien].zero? } }
    end
    shape :duplicate_check, resource: "problems", verb: "GET", path: "/patients/{dfn}/problems/duplicate-check"

    # ORQQPL stock-VistA reads. Use these when the engine wants the
    # stock-VistA lookup/audit surface rather than the IHS BGOPROB writes
    # above. Returns nil / [] for invalid identifiers without raising; a
    # broker that does not serve the RPC raises RpcNotAvailableError, and one
    # that serves it but not to this user raises RpcRefusedError (#363).

    # Candidate problems from the Lexicon: LEXSRCH^ORQQPL1 answers one
    # "lexicon IEN^text^ICD code^ICD IEN^coding system" row per match
    # (ORQQPL1.m: ien^.01^icd^icdifn^system), then a last line with the
    # match count ("669 matches found"), which is not a row. A piece the
    # build leaves empty is nil. LEXSRCH fills the ICD pieces only for a
    # Lexicon entry whose text names an ICD-9-CM, DSM-IV or Title 38 code;
    # on the pinned build no "diabetes" entry does.
    #
    #   lex_search(text) => [{ ien:, description:, code:, code_ien:, coding_system: }, ...]
    def lex_search(text)
      return [] if text.to_s.strip.empty?

      mapper = DataMapper.problem_lex_search
      mapper.lines!(text.to_s).select { |line| line.include?("^") }.map { |line| mapper.parse_one(line) }
    end
    shape :lex_search, resource: "problems", verb: "GET", path: "/problems/lex-search"

    def clinic_search(clinic_ien)
      return [] if invalid_id?(clinic_ien)

      Array(DataMapper.problem_clinic_search.fetch_many(clinic_ien.to_s))
    end
    shape :clinic_search, resource: "problems", verb: "GET", path: "/problems/clinics/{clinic_ien}/search"

    # The problem's detail report: the display text DETAIL^ORQQPL builds,
    # one line per Y(I), joined with newlines; nil for an invalid id or when
    # nothing came back.
    #
    # Formals: DETAIL(Y,DFN,PROBIEN,ID) (ORQQPL.m:21): the problem IEN is the
    # third formal, after the patient. An IEN-only frame put the IEN in DFN
    # and died in M on PROBIEN (#259).
    #
    # One of the patient's problems only (rpms-rpc#919): details lists the
    # patient's problems first (patients_problem?) and sends ORQQPL DETAIL
    # only for an IEN on that list; nil for any other, with only the list
    # sent.
    #
    # The lines (ORQQPL.m:26-59): "NARRATIVE (DIAGNOSIS)", an inactive-code
    # notice when the ICD code is inactive, then labelled lines ("   Onset: ",
    # "  Status: " with /ACUTE or /CHRONIC, " SC Cond: ", "Exposure: ",
    # "Provider: ", "  Clinic: ", "Recorded: ", " Entered: ", " Updated: "),
    # comments and audit history when there are any, and " " spacer lines.
    # They are text, not a caret row (#821).
    def details(dfn, ien)
      return nil unless patients_problem?(dfn, ien)

      text = DataMapper.problem_detail.fetch_text(dfn.to_s, ien.to_s)
      return nil if text.nil? || text.strip.empty?

      text
    end
    shape :details, resource: "problems", verb: "GET", path: "/patients/{dfn}/problems/{ien}"

    # The problem's change history: HIST^ORQQPL2 answers a count line, then
    # one "date^text" row per change, the date as the build prints it
    # ("11/20/26"); or the single line NONE when the problem has none
    # (ORQQPL2.m:10-11). Neither the count nor NONE is a row.
    #
    #   audit_history(dfn, ien) => [{ date: "11/20/26", text: "PROBLEM removed by ..." }, ...]
    #
    # One of the patient's problems only (rpms-rpc#919): nil for an IEN the
    # patient's list does not give (patients_problem?), with only the list
    # sent; [], with nothing sent, for a DFN or IEN that is not a positive
    # integer.
    def audit_history(dfn, ien)
      return [] unless ids?(dfn, ien)
      return nil unless patients_problem?(dfn, ien)

      mapper = DataMapper.problem_audit_history
      mapper.lines!(ien.to_s).select { |line| line.include?("^") }.map { |line| mapper.parse_one(line) }
    end
    shape :audit_history, resource: "problems", verb: "GET", path: "/patients/{dfn}/problems/{ien}/audit-history"

    # The problem's active notes: GETCOMM^ORQQPL2 answers one line per note,
    # the note's text alone (ORQQPL2.m:131-139), across every facility.
    #
    #   comments(dfn, ien) => [{ comment: "..." }, ...]
    #
    # One of the patient's problems only, as audit_history (rpms-rpc#919).
    def comments(dfn, ien)
      return [] unless ids?(dfn, ien)
      return nil unless patients_problem?(dfn, ien)

      DataMapper.problem_comments.lines!(ien.to_s).map { |line| { comment: line } }
    end
    shape :comments, resource: "problems", verb: "GET", path: "/patients/{dfn}/problems/{ien}/comments"

    def init_patient(dfn)
      return nil if invalid_id?(dfn)

      DataMapper.problem_init_patient.fetch_one(dfn.to_s)
    end
    shape :init_patient, resource: "problems", verb: "POST", path: "/patients/{dfn}/problems/init"

    def provider_list(dfn)
      return [] if invalid_id?(dfn)

      Array(DataMapper.problem_provider_list.fetch_many(dfn.to_s))
    end
    shape :provider_list, resource: "problems", verb: "GET", path: "/patients/{dfn}/problems/provider-list"

    # STATUS BEHOPLCV LIST sends to LIST^GMPLUTL3 (GMPLVIEW("ACT"), GMPLUTL3.m:103).
    COVER_SHEET_STATUSES = { active: "A", inactive: "I", all: "" }.freeze

    # The patient's problems as VueCentric's Cover Sheet lists them: BEHOPLCV
    # LIST (LIST^BEHOPLCV -> LIST^GMPLUTL2 -> LIST^GMPLUTL3), in CIAV
    # VUECENTRIC.
    #
    #   cover_sheet(dfn, status: :active)
    #     => [{ ien:, status:, narrative:, icd_code:, onset:, last_modified:,
    #           service_connected:, exposures:, acute:, transcribed:,
    #           snomed_concept:, snomed_designation: }, ...]
    #
    # In the problem list's order (GETPLIST^GMPLMGR1). status: :active lists
    # every problem not INACTIVE, :inactive the inactive ones, :all both. A
    # row (GMPLUTL3.m:84-95, :119) is the PROBLEM (#9000011) IEN, STATUS
    # (.12, internal: A, I, or the IHS E, P, S, O), the PROVIDER NARRATIVE
    # (.05) stripped, the ICD code when it is code-shaped
    # (Mappings::PROBLEM_LIST_ICD_CODE_SHAPE, else nil: on an ICD-10 build
    # the routine's ICD-9 lookup answers "Invalid Code"), DATE OF ONSET
    # (.13) and DATE LAST MODIFIED (.03), "SC" or "NSC" or nil, the special
    # exposures text, acute (PRIORITY 1.14 A, written "*"), transcribed
    # (CONDITION 1.02 T, written "$" when the site shows it), and the SNOMED
    # CT concept and designation ids (800). [] for none ("^No problems
    # found."). Another row without an IEN raises Client::RpcError. nil, with
    # nothing sent, for an id that is not a positive integer.
    def cover_sheet(dfn, status: :active)
      return nil unless ids?(dfn)

      code = COVER_SHEET_STATUSES.fetch(status) { raise ArgumentError, "status must be one of #{COVER_SHEET_STATUSES.keys.join(', ')}" }
      DataMapper.problem_cover_sheet.lines!(dfn.to_s, code).filter_map do |line|
        next if line == "^No problems found."

        cover_sheet_problem(line)
      end
    end
    shape :cover_sheet, resource: "problems", verb: "GET", path: "/patients/{dfn}/problems/cover-sheet"

    # The problem number VueCentric's problem entry proposes for the
    # patient's next problem: BGOPROB NEXTID (NEXTID^BGOPROB ->
    # NEXTID^BGOPROB1), in CIAV VUECENTRIC.
    #
    #   next_id(4) => "DIC-5"
    #
    # The ABBRV (LOCATION #9999999.06, .08) of the signed-on user's
    # facility, "-", and one past the highest NUMBER (#9000011, .07) of the
    # patient's problems at that facility, read from the AA index
    # (BGOPROB1.m:377-383). From 1000 on the routine leaves the number off.
    # The routine does not look the patient up: a patient with no problems
    # there, or none on file, answers number 1. nil when the facility has
    # no abbreviation (the routine answers ""), and, with nothing sent, for
    # an id that is not a positive integer.
    def next_id(dfn)
      return nil unless ids?(dfn)

      id = DataMapper.problem_next_id.lines!(dfn.to_s).first.to_s
      id.empty? ? nil : id
    end
    shape :next_id, resource: "problems", verb: "GET", path: "/patients/{dfn}/problems/next-id"

    # Whether a diagnosis is an asthma diagnosis, as VueCentric's problem
    # entry asks before it offers the asthma classes: BGOASLK CHKASM
    # (CHKASM^BGOASLK -> $$CHECK^BGOASLK), in CIAV VUECENTRIC.
    #
    #   asthma_code?("J45.909") => true
    #   asthma_code?(nil, description_id: "301485011") => true
    #
    # True when the SNOMED CT description is in the EHR IPL ASTHMA DXS
    # subset ($$VALSBTRM^BSTSAPI), else when the ICD code is in the BGP
    # ASTHMA DXS taxonomy ($$ICD^ATXAPI) (BGOASLK.m:10-35). Always false at
    # a site whose agency (DUZ("AG")) is not IHS. nil, with nothing sent,
    # when neither is given, for a description id that is not a positive
    # integer, or for an ICD code with a "^". A reply that is not 1 or 0
    # raises Client::RpcError.
    def asthma_code?(icd_code, description_id: nil)
      params = asthma_params(icd_code, description_id)
      return nil unless params

      raw = DataMapper.problem_asthma_check.lines!(*params).first.to_s
      raise Client::RpcError, "BGOASLK CHKASM answered #{raw.inspect}, neither 1 nor 0" unless %w[0 1].include?(raw)

      raw == "1"
    end
    shape :asthma_code?, resource: "problems", verb: "GET", path: "/problems/asthma-code"

    # The classes VueCentric offers for an asthma problem: BGOPROB GET CLASS
    # (DICLASS^BGOASLK), in CIAV VUECENTRIC.
    #
    #   asthma_classes("J45.909") => [{ value: "1", text: "INTERMITTENT" }, ...]
    #
    # The OUTPUT VALUES (#9001002.911: VALUE .01, OUTPUT VALUE TEXT .02) of
    # the PCC PROBLEM LIST CLASSIFICATION (#9001002.9) +category+ names, in
    # their order, when the diagnosis is an asthma one (as asthma_code?
    # answers; BGOASLK.m:54-66). [] for another diagnosis or a category not
    # on file. nil, with nothing sent, as for asthma_code?, or for a
    # category that is blank or holds a "^". A row with no value raises
    # Client::RpcError.
    def asthma_classes(icd_code, description_id: nil, category: "ASTHMA SEVERITY")
      params = asthma_params(icd_code, description_id)
      return nil unless params && caret_free?(category)

      DataMapper.problem_asthma_classes.lines!([ *params, category ].join("^")).map do |line|
        value, text = line.split("^", 2)
        raise Client::RpcError, "BGOPROB GET CLASS answered a row with no value" if value.to_s.empty?

        { value: value, text: text.to_s }
      end
    end
    shape :asthma_classes, resource: "problems", verb: "GET", path: "/problems/asthma-classes"

    # The ICD-10 map advice VueCentric shows for SNOMED CT concepts on the
    # problem list: BGOPROB2 MAP (MAP^BGOPROB2), in CIAV VUECENTRIC.
    #
    #   map_advice(["57546000"])
    #   => [{ concept_id: "57546000", advice: ["IHS Mapping Advice: ", " ",
    #         "Rule #1   Map Group: 1  Target Code: J45.902", ...] }]
    #
    # One entry per concept, in the order given, with the lines of its map
    # advice in the local BSTS cache ($$I10ADV^BSTSAPI) as the routine
    # numbers them (BGOPROB2.m:5-25). A concept with none answers BSTS's one
    # line, "No mapping advice available". [] for no concepts, with nothing
    # sent. A concept id that is not a positive integer raises
    # ArgumentError before anything is sent. A row that is neither a concept
    # (C^) nor an advice line (~t^), or an advice line before any concept,
    # raises Client::RpcError.
    def map_advice(concept_ids)
      ids = Array(concept_ids).map(&:to_s)
      raise ArgumentError, "a concept id must be a positive integer: #{ids.inspect}" unless ids.all? { |id| ids?(id) }
      return [] if ids.empty?

      list = ids.each_with_index.to_h { |id, i| [ (i + 1).to_s, id ] }
      DataMapper.problem_map_advice.lines!(list).each_with_object([]) do |line, advice|
        kind, number, text = line.split("^", 3)
        if kind == "C" then advice << { concept_id: number.to_s, advice: [] }
        elsif kind == "~t" && advice.last then advice.last[:advice] << text.to_s
        else raise Client::RpcError, "BGOPROB2 MAP answered #{line.inspect}"
        end
      end
    end
    shape :map_advice, resource: "problems", verb: "GET", path: "/problems/map-advice"

    # The members of a BSTS subset, as VueCentric's problem and purpose of
    # visit pickers list one: BGOSNLK SUBSET (SUBSET^BGOSNLK), in CIAV
    # VUECENTRIC.
    #
    #   subset_terms("EHR IPL ASTHMA DXS")
    #   => [{ term: "Asthma", description_id: "301485011", concept_id: "195967001", icd_code: "J45.909" }, ...]
    #
    # Each member of the subset in the local BSTS cache ($$SUBLST^BSTSAPI),
    # in the cache's order, with the ICD code its concept maps to
    # ($$CONC^AUPNSICD; "ZZZ.999" for none) (BGOSNLK.m:32-52). [] for a
    # subset the cache does not hold. nil, with nothing sent, for a name
    # that is blank or holds a "^". A row with no concept raises
    # Client::RpcError.
    def subset_terms(subset)
      return nil unless caret_free?(subset)

      DataMapper.problem_subset_terms.lines!(subset.to_s).map do |line|
        term, description_id, concept_id, icd = line.split("^", -1)
        raise Client::RpcError, "BGOSNLK SUBSET answered a row with no concept" unless ids?(concept_id)

        { term: term.to_s, description_id: description_id.to_s, concept_id: concept_id, icd_code: icd.to_s.empty? ? nil : icd }
      end
    end
    shape :subset_terms, resource: "problems", verb: "GET", path: "/problems/subset-terms"

    # Formals: EDLOAD(RETURN,DA,GMPROV,GMPVAMC) (ORQQPL1.m:83) — the problem
    # IEN, then the provider DUZ, then the facility: an INSTITUTION (#4) IEN,
    # DUZ(2) in the roll-and-scroll Problem List (GMPLUTL.m:89). The pinned
    # registry names them IFN, provider, vamc. GETFLDS^GMPLEDT3 reads
    # GMPVAMC unconditionally to find the facility's note multiple
    # (GMPLEDT3.m:55) and GMPROV to keep only that provider's notes
    # (GMPLEDT3.m:57); an IEN-only frame died in M on GMPVAMC (#364).
    #
    # One of the patient's problems only (rpms-rpc#919): nil for an IEN the
    # patient's list does not give (patients_problem?), with only the list
    # sent.
    #
    # The reply is the problem's fields twice (the :problem_edit_load
    # mapping): :new, the copy an edit changes, and :original, the values on
    # file, the same at load. Each holds every field GETFLDS sends, by
    # Mappings::PROBLEM_EDIT_LOAD_FIELDS, nil when empty, and :notes, the
    # notes this provider wrote at this institution
    # (PROBLEM_EDIT_LOAD_NOTE_PIECES):
    #
    #   edit_load(990055, 148, provider_duz: 206, institution_ien: 7819)
    #   => { new: { diagnosis: { ien: 504091, name: "F32.9" },
    #               status: { code: "A", name: "CHRONIC" }, date_of_onset: #<Date 2026-11-01>, ...,
    #               notes: [ { number: 1, narrative: "Entered in error", status: "A",
    #                          author: { ien: 206, name: "PROFILE,MD" }, ... } ] },
    #        original: { ... } }
    #
    # $C(254), the byte that separates TYPE, FIELD and VALUE, is not UTF-8,
    # so it arrives replaced (Reply). That alone is not an alteration: the
    # result says altered: true only when a VALUE held a replaced byte.
    def edit_load(dfn, ien, provider_duz:, institution_ien:)
      raise ArgumentError, "provider_duz is required (got nil)" if provider_duz.nil?
      raise ArgumentError, "institution_ien is required (got nil)" if institution_ien.nil?
      return nil unless patients_problem?(dfn, ien)

      edit_load_sets(DataMapper.problem_edit_load.lines!(ien.to_s, provider_duz.to_s, institution_ien.to_s))
    end
    shape :edit_load, resource: "problems", verb: "GET",
                      path: "/patients/{dfn}/problems/{ien}/institutions/{institution_ien}/edit-load"

    private

    # SET^BGOPROB formals after RET: DFN, PRIEN, VIEN, ARRAY, SPEC, PIP
    # (BGOPROB.m:242). SPEC=1 takes the caller's mapped ICD.
    def write(dfn, ien, fields)
      raw = DataMapper.problem_set.fetch_scalar(
        dfn.to_s, ien.to_s, "", [ build_p_line(fields) ], "1"
      )

      saved_ien = raw.to_s.match(/\A[1-9]\d*\z/)&.to_s&.to_i
      return { success: false, ien: nil, raw: raw } unless saved_ien

      filed = problem_fields(saved_ien)
      if filed.is_a?(Hash) && filed[".02"] == dfn.to_s && filed[".01"].to_s.match?(/\A[1-9]\d*\z/)
        { success: true, ien: saved_ien, raw: raw }
      else
        { success: false, ien: saved_ien, raw: raw, error: :not_filed }
      end
    rescue RpmsRpc::Client::FrameTooLongError => e
      # A value the wire would mis-frame is refused before anything is sent
      # (#472); this API's contract is a failure hash, so it says why.
      failure.merge(error: e.message)
    end

    # nil when problem `ien` is on file for patient `dfn`; else the refusal:
    # :not_found, :unreadable (see problem_fields) or :wrong_patient.
    def refuse_unless_patients(dfn, ien) = patients_problem(dfn, ien).last

    # [the problem's fields (problem_fields), nil] when it is on file for
    # patient `dfn`; else [nil, the refusal refuse_unless_patients names].
    def patients_problem(dfn, ien)
      filed = problem_fields(ien)
      return [ nil, failure.merge(error: filed) ] if filed.is_a?(Symbol)
      return [ nil, failure.merge(error: :wrong_patient) ] unless filed[".02"] == dfn.to_s

      [ filed, nil ]
    end

    # PROBLEM (#9000011) .01, .02 and .12, internal. :not_found when
    # GETS^DIQ answers an error for the entry; :unreadable when the read
    # cannot be trusted: no reply, or one DdrFileman marks malformed, stray
    # (a field may have been read twice, the later value kept) or altered.
    def problem_fields(ien)
      entry = DdrFileman.gets_entry(file: PROBLEM_FILE, iens: "#{ien},", fields: ".01;.02;.12", flags: "I")
      return :unreadable if entry.nil? || entry[:malformed] || entry[:stray] || entry[:altered]
      return :not_found if entry[:error] || entry[:fields].empty?

      entry[:fields].transform_values { |f| f[:internal].to_s }
    end

    # The status letters GET^BGOPROB takes (BGOPROB.m:33-34, :65, GET2+33).
    INTEGRATED_STATUS_LETTERS = /\A[ASEORIP]+\z/

    def integrated_statuses(statuses)
      return "" if statuses.nil?

      letters = Array(statuses).join.upcase
      raise ArgumentError, "statuses must be letters of ASEORIP, got #{statuses.inspect}" unless letters.match?(INTEGRATED_STATUS_LETTERS)

      letters
    end

    # The reply's rows, one String per row, under the mapping's context. A
    # -n^text first row raises.
    def integrated_lines(mapping, *params)
      client = RpmsRpc.client
      reply = mapping.in_context(client) do
        client.respond_to?(:call_rpc_lines) ? client.call_rpc_lines(mapping.rpc_name, *params) : client.call_rpc(mapping.rpc_name, *params)
      end
      reply = reply.split(/\r\n|\r|\n/) if reply.is_a?(String)
      lines = Array(reply).map { |line| DataMapper.strip_recordset_separators(line.to_s) }.reject(&:empty?)
      raise Client::RpcError, "#{mapping.rpc_name} refused: #{lines.first}" if lines.first && DataMapper.error_row?(lines.first)

      lines
    end

    def integrated_problems(lines)
      problems = []
      lines.each do |line|
        type, *pieces = line.split("^", -1)
        if type == "P"
          problems << integrated_problem(pieces)
        elsif (current = problems.last)
          case type
          when "Q" then current[:qualifiers] << integrated_qualifier(pieces)
          when "N" then current[:notes] << pieces
          else current[:other] << line
          end
        end
      end
      problems
    end

    def integrated_problem(pieces)
      row = INTEGRATED_FIELDS.each_with_index.to_h { |field, i| [ field, pieces[i].to_s ] }
      row[:ien] = row[:ien].to_i
      INTEGRATED_DATES.each { |field| row[field] = external_date(row[field]) }
      row.transform_values! { |v| v == "" ? nil : v }
      INTEGRATED_FLAGS.each { |field| row[field] = row[field] == "1" }
      row.merge(qualifiers: [], notes: [], other: [])
    end

    def integrated_qualifier(pieces)
      kind, ien, snomed, text, provider, date = pieces
      { kind: kind, ien: ien.to_i, snomed_ct: snomed, text: text, provider: provider.to_s.empty? ? nil : provider,
        recorded_on: external_date(date) }
    end

    # MM/DD/YYYY, as FMTDATE^BGOUTL writes a date (FMTE^XLFDT "5ZD"); nil
    # for anything else.
    def external_date(value)
      md = value.to_s.match(%r{\A(\d{2})/(\d{2})/(\d{4})\z})
      md && Date.new(md[3].to_i, md[1].to_i, md[2].to_i)
    rescue ArgumentError
      nil
    end

    def in_context(&) = ContextScope.scoped(RpmsRpc.client, CONTEXT, &)

    # EDLOAD's TYPE to the set it names (ORQQPL1.m:87-88).
    EDIT_LOAD_SETS = { "NEW" => :new, "ORG" => :original }.freeze
    # $C(254): U+00FE, or U+FFFD where it arrived as the lone byte 0xFE,
    # which is not UTF-8 and so is replaced (Reply).
    EDIT_LOAD_DELIMITER = Regexp.union(254.chr(Encoding::UTF_8), Reply::REPLACEMENT)

    # { new:, original: } from EDLOAD's lines, plus altered: true when a
    # VALUE held a replaced byte; nil when no line names a set. Each set has
    # every field's key, in GETFLDS's order, then :notes.
    def edit_load_sets(lines)
      sets = {}
      altered = false
      lines.each do |line|
        type, field, value = line.split(EDIT_LOAD_DELIMITER, 3)
        set = EDIT_LOAD_SETS[type]
        next if set.nil? || value.nil?

        altered ||= value.include?(Reply::REPLACEMENT)
        fields = (sets[set] ||= Mappings::PROBLEM_EDIT_LOAD_FIELDS.values.to_h { |name, _| [ name, nil ] }.merge(notes: []))
        if field.start_with?("10,")
          fields[:notes] << edit_load_note(value) unless field == "10,0"
        elsif (name, kind = Mappings::PROBLEM_EDIT_LOAD_FIELDS[field])
          fields[name] = edit_load_value(value.split("^", 2), kind)
        end
      end
      return nil if sets.empty?

      altered ? sets.merge(altered: true) : sets
    end

    # One note line's VALUE: the 0 node's pieces, then the author's name.
    def edit_load_note(value)
      *node, author_name = value.split("^", -1)
      Mappings::PROBLEM_EDIT_LOAD_NOTE_PIECES.each_with_index.to_h do |(name, kind), i|
        [ name, edit_load_value([ node[i], author_name ], kind) ]
      end
    end

    # [internal, external] as KIND reads it (PROBLEM_EDIT_LOAD_FIELDS); nil
    # for an empty internal value.
    def edit_load_value((internal, external), kind)
      return nil if internal.to_s.empty?

      case kind
      when :pointer then { ien: internal.to_i, name: external.to_s.empty? ? nil : external }
      when :set then { code: internal, name: external.to_s.empty? ? nil : external }
      when :integer then internal.to_i
      when :fileman_date then FilemanDateParser.parse_date(internal)
      when :fileman_datetime then FilemanDateParser.parse_datetime_or_date(internal)
      when :boolean then internal == "1"
      else internal
      end
    end

    # The status names PROB^BGOPROB3 files (BGOPROB3.m:115), keyed by the
    # lower-cased name and by the .12 internal letter each files as. Any other
    # value BGOPROB would file as E (EPISODIC) without saying so (#923), so it
    # is refused here. D (deleted) is not among them: Problem.delete deletes.
    STATUS_NAMES = {
      "chronic" => "Chronic", "a" => "Chronic",
      "inactive" => "Inactive", "i" => "Inactive",
      "sub-acute" => "Sub-acute", "s" => "Sub-acute",
      "episodic" => "Episodic", "e" => "Episodic",
      "social/environmental" => "Social/Environmental", "o" => "Social/Environmental",
      "routine/admin" => "Routine/Admin", "r" => "Routine/Admin",
      "admin" => "Admin"
    }.freeze
    private_constant :STATUS_NAMES

    # [fields with status: as the exact name BGOPROB matches, nil], or
    # [fields, refusal] for a status it does not take. An omitted, nil or
    # empty status is left for the build's own default (BGOPROB3.m:113-114).
    def with_status_name(fields)
      status = fields[:status]
      return [ fields, nil ] if status.nil? || status == ""

      name = status.is_a?(String) && status.valid_encoding? && !status.include?("^") && STATUS_NAMES[status.downcase]
      return [ fields.merge(status: name), nil ] if name

      [ fields, failure.merge(error: "status \"#{status.is_a?(String) ? status.scrub : status}\" is not one BGOPROB SET files " \
                                     "(#{STATUS_NAMES.values.uniq.join(', ')}, or A, I, S, E, O, R)") ]
    end

    # [changes, nil] with status: the name of the .12 letter on file when
    # the edit names none; [changes, refusal] when that letter is not one
    # BGOPROB SET files (#925).
    def with_status_on_file(changes, letter)
      return [ changes, nil ] unless changes[:status].nil? || changes[:status] == ""

      name = letter.to_s.match?(/\A[A-Z]\z/) && STATUS_NAMES[letter.downcase]
      return [ changes.merge(status: name), nil ] if name

      [ changes, failure.merge(error: "status on file \"#{letter}\" is not one BGOPROB SET files back; " \
                                      "name status: to edit this problem") ]
    end

    # [fields with laterality: as its LATERALITY pair, nil], or [fields,
    # refusal] for a value add does not take. Omitted, nil or "" sends none.
    def with_laterality(fields)
      laterality = fields[:laterality]
      return [ fields, nil ] if laterality.nil? || laterality == ""

      name = laterality.is_a?(String) && LATERALITY.keys.find { |key| key.casecmp?(laterality) }
      return [ fields.merge(laterality: LATERALITY.fetch(name)), nil ] if name

      shown = laterality.is_a?(String) ? laterality.scrub : laterality.inspect
      [ fields, failure.merge(error: "laterality \"#{shown}\" is not one BGOPROB SET files (#{LATERALITY.keys.join(', ')})") ]
    end

    def duplicate_entry(pieces)
      row = DUPLICATE_FIELDS.each_with_index.to_h { |field, i| [ field, pieces[i].to_s ] }
      row.merge(
        ien: row[:ien].to_i,
        icd_codes: row[:icd_codes].split(";").reject(&:empty?),
        exact: row[:exact] == "1",
        prompts_laterality: row[:prompts_laterality] == "Y",
        lateralized: row[:lateralized] == "1"
      ).transform_values { |v| v == "" ? nil : v }
    end

    # The P line. Pieces 12 (inpatient diagnosis) and 13 (laterality) are
    # sent only when there is a laterality, so every other line is the one
    # the build has always been sent.
    def build_p_line(fields)
      pieces = PROB_FIELDS.map { |k| fields[k].to_s }
      pieces += [ "", fields[:laterality].to_s ] unless fields[:laterality].to_s.empty?
      ([ "P" ] + pieces).join("^")
    end

    def failure
      { success: false, ien: nil, raw: nil }
    end

    def invalid_id?(value)
      value.nil? || value.to_s.strip.empty? || value.to_i <= 0
    end

    # One BEHOPLCV LIST row (see cover_sheet).
    def cover_sheet_problem(line)
      ien, status, narrative, icd, onset, modified, sc, exposures, acute, transcribed, concept, designation = line.split("^", -1)
      raise Client::RpcError, "BEHOPLCV LIST answered a row without a problem IEN" unless ids?(ien)

      blank = ->(piece) { piece.to_s.strip.empty? ? nil : piece.strip }
      icd = icd.to_s.strip
      { ien: ien.to_i, status: blank.(status), narrative: narrative.to_s.strip,
        icd_code: icd.match?(Mappings::PROBLEM_LIST_ICD_CODE_SHAPE) ? icd : nil,
        onset: FilemanDateParser.parse_date(onset.to_s), last_modified: FilemanDateParser.parse_datetime_or_date(modified.to_s),
        service_connected: blank.(sc), exposures: blank.(exposures), acute: acute == "*", transcribed: transcribed == "$",
        snomed_concept: blank.(concept), snomed_designation: blank.(designation) }
    end

    def ids?(*values) = values.all? { |value| value.to_s.match?(/\A[1-9]\d*\z/) }

    # Text the routine reads as one ^-piece: not blank, no "^".
    def caret_free?(value) = !value.to_s.strip.empty? && !value.to_s.include?("^")

    # [ICD code, SNOMED CT description id] as $$CHECK^BGOASLK takes them,
    # or nil when neither is given or either cannot be one piece.
    def asthma_params(icd_code, description_id)
      icd = icd_code.to_s.strip
      description = description_id.to_s
      return nil if icd.empty? && description.empty?
      return nil if icd.include?("^") || !(description.empty? || ids?(description))

      [ icd, description ]
    end

    # Whether the problem is one of the patient's: on the list for_patient
    # reads (ORQQPL PROBLEM LIST with STATUS "", every status). The reads
    # that take a problem IEN alone (details, integrated_entry,
    # audit_history, comments, edit_load) ask this first and read nothing
    # else for an IEN the list does not give (rpms-rpc#919). False, with
    # nothing sent, for a DFN or IEN that is not a positive integer.
    def patients_problem?(dfn, ien)
      return false unless ids?(dfn, ien)

      for_patient(dfn).any? { |row| row[:ien].to_s == ien.to_s }
    end
  end
end
