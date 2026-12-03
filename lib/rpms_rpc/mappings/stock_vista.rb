# frozen_string_literal: true

require_relative "../data_mapper"

# Stock-VistA RPC response mappings (kernel + clinical namespaces that
# exist on any VistA: ORW*/ORQQ*/TIU/XUS/DDR/VAFC/...).
# Bucketed here ahead of the vista-rpc extraction; registers into the
# same DataMapper registry as mappings/ihs.rb. Loaded via
# `require "rpms_rpc/mappings"` — see ../mappings.rb.
module RpmsRpc
  module Mappings
    # ========================================================================
    # PATIENT (ORWPT*)
    # ========================================================================

    # ORWPT SELECT — core patient demographics
    # Format: NAME^SEX^DOB^SSN^LOCIEN^LOCNM^RMBD^CWAD^SENSITIVE^ADMITTED^CONV^SC^SC%^ICN^AGE^TS
    # SENSITIVE (piece 9) is 1 for a record DG SECURITY LOG (#38.1) marks
    # sensitive, else 0 (rpms-rpc#946).
    DataMapper.define(:patient_select) do |m|
      m.rpc "ORWPT SELECT"
      m.field 0,  :name
      m.field 1,  :sex
      m.field 2,  :dob,       :fileman_date
      m.field 3,  :ssn
      m.field 8,  :sensitive, :boolean
      m.field 14, :age,       :integer
    end

    # ORWPT ID INFO — patient identifier projection.
    # Verified format (IDINFO^ORWPT: ORWPT.m:6-11 — header line 7
    # "PID^DOB^SEX^VET^SC%^WARD^RM-BED^NAME", REC construction line 10):
    #   PID[1]^DOB[2]^SEX[3]^VET[4]^SC%[5]^WARD[6]^RM-BED[7]^NAME[8]
    # VET is the VETERAN (Y/N) flag and WARD the current ward location.
    # The prior declaration read piece 4 as :race_code and piece 6 as
    # :site_ien — the captured "N" at piece 4 is the veteran flag, and
    # piece 6 is empty for an outpatient; neither value was ever what it
    # claimed (#191, caught by the wire-contract gate against a live capture;
    # proven live now by test/live/patient_live_test.rb).
    # Despite the "ID INFO" name, this RPC does NOT return address,
    # city, state, zip, phone, tribal enrollment, service area, or
    # coverage — those fields were hallucinated in the prior mapping and
    # have NO known RPC source (an earlier attribution to an invented RPC
    # family was removed — docs/rpcs.md, BHDPTRPC provenance notes). IHS
    # demographic/tribal detail lives in file #9000001 (^AUPNPAT), read
    # via DDR GETS ENTRY DATA (RpmsRpc::Tribal / RpmsRpc::DdrFileman).
    DataMapper.define(:patient_id_info) do |m|
      m.rpc "ORWPT ID INFO"
      m.field 0, :ssn
      m.field 1, :dob, :fileman_date
      m.field 2, :sex
      m.field 3, :veteran
      m.field 4, :sc_percent
      m.field 5, :ward_location
      m.field 6, :room_bed
      m.field 7, :name
    end

    # ORWPT LIST ALL — one page of the PATIENT "B" index (multi-line).
    # LISTALL^ORWPT (ORWPT.m) sets every row to DFN^NAME^^^^NAME: pieces 3-5
    # are always empty and piece 6 repeats the name. The RPC sends no sex and
    # no date of birth, so none is mapped (#352, ADR 0008).
    DataMapper.define(:patient_list) do |m|
      m.rpc "ORWPT LIST ALL"
      m.field 0, :dfn, :integer
      m.field 1, :name
    end

    # ORWPT FULLSSN — SSN lookup. Live shape against staging
    # (Mickey's SSN 000009999):
    #   "3^MOUSE,MICKEY M^2100214^000009999"
    DataMapper.define(:patient_ssn) do |m|
      m.rpc "ORWPT FULLSSN"
      m.field 0, :dfn,  :integer
      m.field 1, :name
      m.field 2, :dob,  :fileman_date
      m.field 3, :ssn
    end

    # ORWPT APPTLST — patient appointments (multi-line)
    # Format: APPTTIME^LOCIEN^LOCNAME^EXTSTATUS (APPTLST^ORWPT: ORWPT.m:151-162).
    # APPTTIME is the appointment's FileMan date and time (piece 1 of
    # ^UTILITY("VASD",$J,n,"I")), so it maps to a Time; read as a date it
    # lost the hour (#221).
    DataMapper.define(:patient_appointments) do |m|
      m.rpc "ORWPT APPTLST"
      m.field 0, :datetime,     :fileman_datetime
      m.field 1, :location_ien, :integer
      m.field 2, :location
      m.field 3, :status
    end

    # ORQQAL LIST — patient allergies (multi-line)
    # Wire per LIST^ORQQAL (ORQQAL.m:8,14 over EN1^GMRAOR1):
    #   ALLERGY_IEN ^ AGENT ^ SEVERITY ^ SIGNS(";"-joined — ORQQAL.m:18-21)
    # Assessment-state sentinels "^No Allergy Assessment" / "^No Known
    # Allergies" / "^No allergies found." (ORQQAL.m:12-15) are filtered by
    # DataMapper's sentinel guard; the three-state assessment result is
    # surfaced by RpmsRpc::Allergy.assessment.
    DataMapper.define(:allergy_list) do |m|
      m.rpc "ORQQAL LIST"
      m.field 0, :ien
      m.field 1, :allergen
      m.field 2, :severity
      m.field 3, :signs
    end

    # ORQQPL LIST — patient problem list (multi-line).
    # Verified format (LIST^ORQQPL: ORQQPL.m:3-18 — the row is a reshuffle
    # of the LIST^GMPLUTL3 array, GMPLUTL3.m:76-124: IFN^ST^NARR^ICD^ONSET^
    # LASTMOD^SC^SP^priority^transcribed^SCTC^SCTD; ORQQPL emits
    # $P(X,U)_U_$P(X,U,3)_U_$P(X,U,2)_U_$P(X,U,4..8)_U_$P(X,U,10)_U_
    # $P(X,U,9)_U_""_U_DETAIL):
    #   IEN[1]^NARRATIVE[2]^STATUS[3]^ICD[4]^ONSET[5]^LAST MODIFIED[6]^
    #   SC[7]^SPEXP[8]^TRANSCRIBED($)[9]^PRIORITY(*)[10]^^DETAIL[12]^#(13)
    # Piece 13 "#" alone is the inactive-ICD branch (ORQQPL.m:15-16),
    # whatever piece 4 holds — a real retired code or $$ICDDX error text.
    # That row parses :inactive_icd true and :transcribed nil (piece 9's "#"
    # is the branch marker, not a transcribed flag). A retired code is kept:
    # :icd_code is the code and :inactive_icd flags it, as CPRS shows it
    # with the "#" (#532; live: "203.1" on bcer-9.0-20261109-d3adcff-ydb).
    # On every row :icd_code keeps piece 4 only when it is code-shaped after surrounding
    # whitespace is stripped (PROBLEM_LIST_ICD_CODE_SHAPE, one alternation:
    # ICD-10-CM [A-Z][0-9][0-9A-Z] with an optional dot and 1-4
    # alphanumerics; ICD-9-CM numeric other than 000, with an optional dot
    # and 1-2 digits; V codes; E codes with at most one decimal digit).
    # Anything else — any $$ICDDX/^ICDCODE failure text, "-1", empty, "000",
    # "E849.00" — is nil. A code-shaped value is the stripped token. Any
    # other row has :inactive_icd false. Every other piece is unchanged.
    #
    # Boxes without ICD*18.0*6 return $$ICDDX/^ICDCODE failure texts other
    # than a leading "Invalid Code", so a prefix check accepts those misses
    # as codes. The shape is the whole rule.
    PROBLEM_LIST_ICD_CODE_SHAPE =
      /\A(?:[A-Z][0-9][0-9A-Z](?:\.[0-9A-Z]{1,4})?|(?!000)\d{3}(?:\.\d{1,2})?|V\d{2}(?:\.\d{1,2})?|E\d{3}(?:\.\d)?)\z/
    # STATUS is #9000011 field .12 internal ("A"/"I" — GMPLUTL3.m NODE0
    # "$P(GMPLZ0,U,12)"). The prior declaration swapped STATUS and
    # DESCRIPTION and invented RECORDED_DATE / PROVIDER_DUZ at pieces 6-7
    # (really LAST MODIFIED — ^AUPNPROB 0-node piece 3 — and SERVICE
    # CONNECTED): same fabrication class as the old ORQQVI mapping. "No
    # problems" comes back as the sentinel row "^No problems found."
    # (ORQQPL.m:17) — piece 1 empty, so :ien is blank and callers drop it.
    DataMapper.define(:problem_list) do |m|
      m.rpc "ORQQPL LIST"
      m.field 0, :ien
      m.field 1, :description
      m.field 2, :status
      m.field 3, :icd_code, :string, terminology: :icd10
      m.field 4, :onset_date,    :fileman_date
      m.field 5, :last_modified, :fileman_date
      m.field 6, :service_connected
      m.field 7, :special_exposures
      m.field 8, :transcribed
      m.field 9, :priority
      # Piece 13 (ORQQPL.m:15-16). The wire token is "#", not a boolean;
      # after_row turns that marker into inactive_icd true/false.
      m.field 12, :inactive_icd
      m.after_row do |row, parts|
        # Piece 13 "#" is the inactive-ICD branch, whatever piece 4 holds.
        # On either branch :icd_code is the stripped piece 4 token when it
        # matches PROBLEM_LIST_ICD_CODE_SHAPE (no case fold), so a retired
        # code comes back flagged by :inactive_icd. $$ICDDX/^ICDCODE failure
        # text, "-1", and empty are nil.
        inactive = parts[12] == "#"
        token = parts[3].to_s.strip
        row[:icd_code] = token.match?(PROBLEM_LIST_ICD_CODE_SHAPE) ? token : nil
        row[:transcribed] = nil if inactive
        row[:inactive_icd] = inactive
        row
      end
    end

    # ORQQPL coverage — problem-list lookups + audit; the gem's problem writes
    # are BGOPROB SET / DEL (mappings/ihs.rb, rpms-rpc#527). Wire field
    # formats below are best-effort pending broker trace capture; mapping
    # names + RPC bindings are deliberate so the API layer can dispatch
    # without re-deriving names. Callers using fetch_scalar / fetch_many on
    # these mappings will get raw strings + simple keyed rows respectively.

    # Best-effort field positions pending broker trace capture for
    # problem_clinic_search / problem_provider_list — wire formats below
    # mirror the closest analogous ORQQPL RPC (problem_list) and the standard
    # VistA "IEN^DESCRIPTION..." convention. Refine when trace capture lands.
    # problem_audit_history, problem_comments, problem_detail,
    # problem_edit_load and problem_lex_search are read from captured replies
    # (#821, #872, #957).

    # HIST^ORQQPL2: a count line, then "date^text" rows (Problem.audit_history).
    DataMapper.define(:problem_audit_history) do |m|
      m.rpc "ORQQPL AUDIT HIST"
      m.field 0, :date
      m.field 1, :text
    end

    DataMapper.define(:problem_check_duplicate) do |m|
      m.rpc "ORQQPL CHECK DUP"
    end

    DataMapper.define(:problem_clinic_filter_list) do |m|
      m.rpc "ORQQPL CLIN FILTER LIST"
    end

    DataMapper.define(:problem_clinic_search) do |m|
      m.rpc "ORQQPL CLIN SRCH"
      m.field 0, :ien
      m.field 1, :description
    end

    # DETAIL(Y,DFN,PROBIEN,ID) (ORQQPL.m:21): a display report in Y(I), one
    # text line per node (ORQQPL.m:26-59), not caret rows.
    DataMapper.define(:problem_detail) do |m|
      m.rpc "ORQQPL DETAIL"
      m.text_blob :detail_text
    end

    # EDLOAD(RETURN,DA,GMPROV,GMPVAMC) (ORQQPL1.m:83-90): the problem's fields
    # as GETFLDS^GMPLEDT3 reads them (GMPLEDT3.m:40-61), one line per field,
    # TYPE $C(254) FIELD $C(254) VALUE (LOADFLDS, ORQQPL1.m:92-108). The lines
    # come in two complete sets, NEW first: NEW is GMPFLD, the copy an edit
    # changes, and ORG is GMPORIG, the values on file; GETFLDS copies one into
    # the other, so at load they hold the same values. FIELD is a PROBLEM
    # (#9000011) field number, below; VALUE is internal^external
    # (GMPLEDT3.m:43-51), or empty for an empty field. Each set ends with the
    # notes: FIELD "10,0" carries their count and "10,n" one note, below.
    # Problem.edit_load reads the lines through these tables.
    DataMapper.define(:problem_edit_load) do |m|
      m.rpc "ORQQPL EDIT LOAD"
    end

    # FIELD => [attribute, how VALUE reads], for every field GETFLDS sends
    # (GMPLEDT3.m:43; LOADFLDS stops at 10, so 80001-80005 are never sent).
    # Names are the PROBLEM file's; 1.17 and 1.18 are not in the IHS file, so
    # they always arrive empty, and are named from GMPLEDT3's prompts (FLDS).
    # :pointer is { ien:, name: }, the name being the external value, the
    # pointed-to entry's .01 (an ICD DIAGNOSIS (#80) entry's is its code).
    # :set is { code:, name: }. 1.02 is the code alone: GETFLDS sends no
    # external for it (GMPLEDT3.m:49). The dates read their internal value,
    # so an imprecise date (no day) is nil, as in problem_list. :boolean is
    # a YES/NO field, 1 or 0 (the externals GETFLDS sends for 1.11-1.18 are
    # labels of the field, not its value, GMPLEDT3.m:53-54).
    PROBLEM_EDIT_LOAD_FIELDS = {
      ".01" => [ :diagnosis, :pointer ],
      ".03" => [ :date_last_modified, :fileman_datetime ],
      ".05" => [ :provider_narrative, :pointer ],
      ".08" => [ :date_entered, :fileman_date ],
      ".12" => [ :status, :set ],
      ".13" => [ :date_of_onset, :fileman_date ],
      "1.01" => [ :problem, :pointer ],
      "1.02" => [ :condition, :string ],
      "1.05" => [ :responsible_provider, :pointer ],
      "1.06" => [ :service, :pointer ],
      "1.07" => [ :date_resolved, :fileman_date ],
      "1.08" => [ :clinic, :pointer ],
      "1.09" => [ :date_recorded, :fileman_date ],
      "1.1" => [ :service_connected, :boolean ],
      "1.11" => [ :agent_orange_exposure, :boolean ],
      "1.12" => [ :ionizing_radiation_exposure, :boolean ],
      "1.13" => [ :persian_gulf_exposure, :boolean ],
      "1.14" => [ :priority, :set ],
      "1.15" => [ :head_and_or_neck_cancer, :boolean ],
      "1.16" => [ :military_sexual_trauma, :boolean ],
      "1.17" => [ :combat_vet, :boolean ],
      "1.18" => [ :shipboard_hazard_and_defense, :boolean ]
    }.freeze

    # A note line's VALUE, by piece: the note's 0 node in the NOTE multiple
    # (#9000011.1111), with piece 2 set to the entry in the problem's NOTE
    # FACILITY multiple that holds it (GMPLEDT3.m:58-60), and then the
    # author's name, appended after one more caret (ORQQPL1.m:101-106), so it
    # is always the last piece. Only the notes GMPROV wrote at GMPVAMC are
    # sent (GMPLEDT3.m:55-57). Pieces 7-9 are set only on a note entered in
    # error. :author is { ien:, name: }.
    PROBLEM_EDIT_LOAD_NOTE_PIECES = [
      [ :number, :integer ],
      [ :facility_entry, :integer ],
      [ :narrative, :string ],
      [ :status, :string ],
      [ :date_added, :fileman_date ],
      [ :author, :pointer ],
      [ :entered_in_error_by, :integer ],
      [ :reason_entered_in_error, :string ],
      [ :entered_by, :integer ]
    ].freeze

    DataMapper.define(:problem_init_patient) do |m|
      m.rpc "ORQQPL INIT PT"
      m.field 0, :dfn
      m.field 1, :name
    end

    DataMapper.define(:problem_init_user) do |m|
      m.rpc "ORQQPL INIT USER"
    end

    # GETCOMM^ORQQPL2: one line per active note, its text alone (Problem.comments).
    DataMapper.define(:problem_comments) do |m|
      m.rpc "ORQQPL PROB COMMENTS"
      m.field 0, :comment
    end

    # LEXSRCH^ORQQPL1: "lexicon IEN^text^ICD code^ICD IEN^coding system", then
    # a match-count line (Problem.lex_search).
    DataMapper.define(:problem_lex_search) do |m|
      m.rpc "ORQQPL PROBLEM LEX SEARCH"
      m.field 0, :ien
      m.field 1, :description
      m.field 2, :code
      m.field 3, :code_ien
      m.field 4, :coding_system
    end

    DataMapper.define(:problem_problem_list) do |m|
      m.rpc "ORQQPL PROBLEM LIST"
    end

    DataMapper.define(:problem_provider_filter_list) do |m|
      m.rpc "ORQQPL PROV FILTER LIST"
    end

    DataMapper.define(:problem_provider_list) do |m|
      m.rpc "ORQQPL PROVIDER LIST"
      m.field 0, :duz, :string, pointer: { file: 200 }
      m.field 1, :name
    end

    DataMapper.define(:problem_save_view) do |m|
      m.rpc "ORQQPL SAVEVIEW"
    end

    DataMapper.define(:problem_service_filter_list) do |m|
      m.rpc "ORQQPL SERV FILTER LIST"
    end

    DataMapper.define(:problem_service_search) do |m|
      m.rpc "ORQQPL SRVC SRCH"
    end

    DataMapper.define(:problem_user_categories) do |m|
      m.rpc "ORQQPL USER PROB CATS"
    end

    DataMapper.define(:problem_user_list) do |m|
      m.rpc "ORQQPL USER PROB LIST"
    end

    # GMV GET VITAL TYPE IEN — TYPE^GMVUTL8 (GMVUTL8.m:30-37): the FILE
    # 120.51 IEN for a vital type NAME (the "B" index, not the
    # abbreviation), or -1 / 0 when there is none.
    DataMapper.define(:gmv_vital_type_ien) do |m|
      m.rpc "GMV GET VITAL TYPE IEN"
      m.context "OR CPRS GUI CHART"
      m.scalar :type_ien
    end

    # GMV ADD VM — EN1^GMVDCSAV(RESULT,GMVDATA) (GMVDCSAV.m:14-30): one
    # FILE 120.5 row per call. GMVDATA is
    # DATETIME^DFN^TYPE_IEN;READING;O2^LOCATION_IEN^DUZ*QUAL:QUAL.
    # A clean save leaves RESULT empty; a FileMan error adds
    # "ERROR: <text>" lines (MSG/FMERROR, GMVDCSAV.m:80-97).
    DataMapper.define(:gmv_add_vm) do |m|
      m.rpc "GMV ADD VM"
      m.context "OR CPRS GUI CHART"
      m.field 0, :message
    end

    # GMV EXTRACT REC — GETVM^GMVGETD (GMVGETD.m:17-31), param
    # DFN^END^ABBREVIATION^START. Rows are "<120.5 IEN>^MM/DD/YY@HH:MM
    # <type> <reading>..." (GMVGETD2.m:9-36); none in range is the single
    # row "0^NO ... ENTERED WITHIN THIS PERIOD" (GMVGETD.m:28).
    DataMapper.define(:gmv_extract_rec) do |m|
      m.rpc "GMV EXTRACT REC"
      m.context "OR CPRS GUI CHART"
      m.field 0, :ien
      m.field 1, :text
    end

    # ORQQVI VITALS — the patient's MOST RECENT vital per type, optionally
    # within a date range. NOT full history: the #8994 registry dispatches
    # this RPC name to FASTVIT^ORQQVI
    # (.broker_dumps_8994_20260607.txt:565 "ORQQVI VITALS^FASTVIT^ORQQVI"),
    # which returns at most ONE row per vital type — the newest in range
    # (FASTVIT^ORQQVI: ORQQVI.m:64-91; per-type newest-first walk with
    # `Q:OK` — VITAL^ORQQVI: ORQQVI.m:104-105, MSR^ORQQVI: ORQQVI.m:170-171).
    # Params: DFN, start date, end date (FileMan; both optional —
    # ORQQVI.m:74-78 defaults to all time).
    # Verified format (header ORQQVI.m:66-67 "vital measurement ien^vital
    # type^rate^date/time taken"; row construction ORQQVI.m:113 (VA path) /
    # ORQQVI.m:179 (IHS V MEASUREMENT path, taken when DUZ("AG")="I" —
    # ORQQVI.m:96)):
    #   MEASUREMENT_IEN[1]^TYPE[2]^VALUE(rate)[3]^DATETIME[4]^
    #   DISPLAY[5]^METRIC_DISPLAY[6]^QUALIFIERS[7]
    # An earlier revision of this mapping declared IEN^TYPE^DATETIME^VALUE —
    # that shape belongs to a DIFFERENT registered RPC, "ORQQVI VITALS FOR
    # DATE RANGE" → VITALS^ORQQVI (see :vitals_for_date_range below); the
    # mapping had been verified against the wrong routine tag. Resolve the
    # registry name→tag row FIRST, then read that tag.
    # TYPE abbreviations differ by path: the IHS branch emits ^AUTTMSR
    # abbreviations (TMP/PU/RS/BP/HT/WT/PA/O2 — ORQQVI.m:164), the VA
    # branch T/P/R/BP/HT/WT/PN/POX. On the IHS branch MEASUREMENT_IEN is a
    # V MEASUREMENT (#9000010.01) IEN (^PXRMINDX(9000010.01,...) walk,
    # ORQQVI.m:170-171); on the VA branch it is a GMRV #120.5 IEN.
    # DISPLAY is the value with US unit text ("98.6 F"), METRIC_DISPLAY the
    # conversion ("(37.0 C)") where one applies (ORQQVI.m:180-223);
    # QUALIFIERS is piece 7 (ORQQVI.m:224). POX rows carry supplemental O2
    # flow at piece 8 (ORQQVI.m:211) — undeclared here. There is NO units
    # piece and NO sentinel row: FASTVIT returns nothing when no vitals
    # exist (the "^No vitals found." sentinel belongs to VITALS^ORQQVI,
    # ORQQVI.m:24). Callers needing units/service-category should use
    # RpmsRpc::Measurement (BGOVMSR + BEHOENCX + BEHOVM2 composition).
    #
    # SITE CAVEAT — on an IHS-agency box running the SHIPPED routine this
    # RPC returns ONE row, not one per type. VITAL^ORQQVI dispatches to
    # MSR^ORQQVI passing the row counter BY VALUE
    # ("D MSR(VITAL,ABBREV,DFN,.ORY,CNT,F1,F2)" — bcer-9.0-ydb
    # r/ORQQVI.m:96; note CNT with no leading dot), so each per-type call
    # resets the counter and every vital overwrites ORY(1) — only the last
    # type walked survives. openrpms carries a corrected overlay passing
    # ".CNT" (reconciliation/yottadb-ubuntu/ORQQVI.m:103). A single-row
    # reply for a patient with several vitals is this bug, not an empty
    # chart: check the site's routine before chasing the data.
    DataMapper.define(:vitals) do |m|
      m.rpc "ORQQVI VITALS"
      m.field 0, :measurement_ien, :integer
      m.field 1, :type
      m.field 2, :value
      m.field 3, :recorded_date, :fileman_datetime
      m.field 4, :display
      m.field 5, :metric_display
      m.field 6, :qualifiers
    end

    # ORQQVI VITALS FOR DATE RANGE — every vital in a date range, one row
    # per measurement (registry: .broker_dumps_8994_20260607.txt:795
    # "ORQQVI VITALS FOR DATE RANGE^VITALS^ORQQVI"). Params: DFN, start,
    # end (FileMan date/times).
    # Verified format (VITALS^ORQQVI: ORQQVI.m:4-26 — header ORQQVI.m:6
    # "vital measurement ien^vital type^date/time taken^rate", row
    # construction ORQQVI.m:23):
    #   MEASUREMENT_IEN[1]^TYPE[2]^DATETIME[3]^VALUE(rate)[4]
    # HONEST LIMITATION — this tag reads ONLY the GMRV VITAL MEASUREMENT
    # file (#120.5) via EN1^GMRVUT0 (ORQQVI.m:13-16) and, unlike
    # VITAL^ORQQVI (ORQQVI.m:96), has NO IHS DUZ("AG")="I" branch: on an
    # RPMS system whose vitals live only in V MEASUREMENT (#9000010.01) it
    # returns the sentinel row "^No vitals found." (ORQQVI.m:24 — piece 1
    # empty, so :measurement_ien is nil and callers drop it). Where rows DO
    # come back, MEASUREMENT_IEN is a #120.5 IEN — NOT a V MEASUREMENT
    # IEN; do not feed it to #9000010.01 reads (DDR GETS, Measurement.find).
    DataMapper.define(:vitals_for_date_range) do |m|
      m.rpc "ORQQVI VITALS FOR DATE RANGE"
      m.field 0, :measurement_ien, :integer
      m.field 1, :type
      m.field 2, :recorded_date, :fileman_datetime
      m.field 3, :value
    end

    # ========================================================================
    # PRACTITIONER (ORWU*)
    # ========================================================================

    # ORWU USERINFO — info about the AUTHENTICATED session user. Takes
    # no params; broker raises <PARAMETER> when given any. Returns one
    # caret-delimited line, USERINFO^ORWU's REC (ORWU.m:12-25):
    #   DUZ^NAME^USRCLS^CANSIGN^ISPROVIDER^ORDERROLE^NOORDER^DTIME^
    #   COUNTDOWN^ENABLEVERIFY^NOTIFYAPPS^MSGHANG^DOMAIN^SERVICE^...
    # Declared here: [0] DUZ, [1] NAME (file 200 .01), [2] USRCLS, [12]
    # DOMAIN ($$KSP^XUPARAM("WHERE"), :31) and [23] the station.
    # USRCLS is computed from the user's order keys (ORWU.m:19): 3 ORES,
    # 2 ORELSE, 1 OREMAS, 0 none. It is the user class the sign-on result
    # Authentication.user_type reports (#236).
    # Live, bcer-9.0-20260930 (YDB), under CIAV VUECENTRIC:
    #   "200^PROVIDER,TEST^0^0^0^0^0^99999^20^1^1^5^DEMO.IHS.GOV^0^180^...^8904^^0"
    #   "4^MANAGER,SYSTEM^3^1^1^3^0^99999^20^1^1^5^DEMO.IHS.GOV^1^180^...^8904^^0"
    DataMapper.define(:practitioner_info) do |m|
      m.rpc "ORWU USERINFO"
      m.field 0,  :duz,           :integer
      m.field 1,  :name
      m.field 2,  :user_class,    :integer
      m.field 2,  :usrcls                 # the same piece as sent: Authentication.user_type validates it raw
      m.field 7,  :timed_read             # DTIME, seconds: Authentication.timed_read
      m.field 12, :kernel_domain
      m.field 23, :site_ien,      :integer
    end

    # TIU DIV AND CLASS INFO — USERINFO^TIUSRVT1(ORY,USER) (TIUSRVT1.m:64-78),
    # for any NEW PERSON IEN, in OR CPRS GUI CHART. One "KIND^IEN" row per
    # role the user holds:
    #   D^ien  a DIVISION (#200 field 16) the user may sign on to: an
    #          INSTITUTION (#4) IEN (:67-69)
    #   C^ien  a USR CLASS (#8930) the user is an active member of today,
    #          per $$ISA^USRLM (:71-75); every user is a member of USER
    #   S^ien  the user's SERVICE/SECTION (#49), field 29 (:76-77)
    # Live, bcer-9.0-20261005 (YDB), DUZ 4: "D^7819" "C^55" "C^546" "C^561" "S^1".
    DataMapper.define(:practitioner_roles) do |m|
      m.rpc "TIU DIV AND CLASS INFO"
      m.field 0, :kind
      m.field 1, :ien
    end

    # ORWU NEWPERS — multi-line user/practitioner search. Live shape
    # against staging is IEN^NAME (2 pieces); the TITLE piece declared
    # in earlier versions doesn't appear in this broker's response.
    # IEN/DUZ kept as :string because FileMan permits fractional IENs
    # (e.g., ".5" for Postmaster, ".6" for Shared,Mail) which :integer
    # coercion would collapse to 0.
    DataMapper.define(:practitioner_list) do |m|
      m.rpc "ORWU NEWPERS"
      m.field 0, :ien
      m.field 1, :name
    end

    DataMapper.define(:user_management_user_list) do |m|
      m.rpc "ORWU NEWPERS"
      m.field 0, :duz
      m.field 1, :name
    end

    # ========================================================================
    # CLINICAL DATA (ORQQPS*)
    # ========================================================================

    # ORQQPS LIST — condensed medication list (multi-line). Registry:
    # .broker_dumps_8994_20260607.txt:576 "ORQQPS LIST^LIST^ORQQPS".
    # Verified format (LIST^ORQQPS: ORQQPS.m:4-55 — header ORQQPS.m:5
    # "id^nameform^stop date^route^schedule/infusion rate^refills
    # remaining"; row construction ORQQPS.m:32/37 (IV), 42 (unit dose),
    # 47 (outpatient)):
    #   ID[1]^NAME[2]^STOP_DATE[3]^ROUTE[4]^SCHEDULE[5]^REFILLS[6]
    # ID is the pharmacy order id string PSOORRL emits (e.g. "403R;O") —
    # NOT a bare file-50 pointer. STOP_DATE is FileMan (piece 4 of the
    # ^TMP("PS") node — the reverse-chronology sort key, ORQQPS.m:45).
    # SCHEDULE carries the infusion rate for IV rows (ORQQPS.m:32) and the
    # schedule otherwise; REFILLS is present on outpatient rows only
    # (ORQQPS.m:47). The prior declaration
    # (IEN^DRUG_NAME^SIG^STATUS^LAST_FILL^REFILLS^PROVIDER) was fabricated —
    # there is no SIG/STATUS/PROVIDER piece on this wire. "No medications"
    # comes back as the sentinel row "^No medications found."
    # (ORQQPS.m:53) — piece 1 empty, so :id is blank and callers drop it.
    DataMapper.define(:medication_list) do |m|
      m.rpc "ORQQPS LIST"
      m.field 0, :id
      m.field 1, :name, :string, terminology: :rxnorm
      m.field 2, :stop_date, :fileman_date
      m.field 3, :route
      m.field 4, :schedule
      m.field 5, :refills, :integer
    end

    # ORWPS ACTIVE — active inpatient and outpatient medications
    # (ACTIVE^ORWPS, ORWPS.m:17-51). The broker frame is DFN only
    # (ACTIVE(LST,DFN); LST is the return array — broker_8994
    # "ORWPS ACTIVE^ACTIVE^ORWPS^2"). Each medication is one "~" header,
    # then instruction lines and "t"-prefixed comment lines until the next
    # "~" (ORWPS.m:45-48):
    #   ~TYPE^FIELDS
    # FIELDS is ^TMP("PS",$J,n,0) from OCL^PSOORRL. Status is piece 9 for
    # every row type — outpatient PSOORRL.m:21-25 (ST appended at :25),
    # unit dose PSJORRE.m:42 (STAT), non-VA TMPBLD PSOORRL.m:122-123 —
    # so on the wire ("~"_TYPE_U_FIELDS, ORWPS.m:45) it is piece 10 of the
    # header. Stop/expiration is piece 4, a FileMan date (PSOORRL.m:21
    # $P(RX2,"^",6); PSJORRE.m:42 $P(ND2,U,4); IV PSJORRE.m:70), except
    # non-VA: TMPBLD never sets piece 4 (PSOORRL.m:122-123) and ORWPS fills
    # it from NVSDT, the CPRS start date, which can belong to another drug
    # (ORWPS.m:25, :44, :116-118). An NV record therefore has :stop_date nil
    # and no :start_date. :instructions and :comments are Arrays of logical
    # lines: the first line of a channel, or a line starting with "\", begins
    # a new logical line (the "\" is dropped; ORWPS.m:43, :64, :81, :108);
    # any other line is appended as sent (ORWPS.m:66, :82, :109; PSOORRL.m:48),
    # then each logical line is stripped. A "t" prefix is removed from comment
    # lines before that reassembly. The typed tree is not one caret-row per
    # line; api/medication.rb groups it. This does not replace :medication_list
    # (ORQQPS LIST).
    DataMapper.define(:medication_active) do |m|
      m.rpc "ORWPS ACTIVE"
      m.text_blob :active_text
    end

    # PSB COVERSHEET1 — BCMA's cover sheet of a patient's inpatient medication
    # orders and their administrations (RPC^PSBCSUTL(RESULTS,DFN,EXPWIN),
    # PSBCSUTL.m:17; ADM rows from ADM^PSBCSUTX). GLOBAL ARRAY of ORD, ORC,
    # ORF, DD, ADD, SOL, ID, ADM, CMT and END lines, parsed by RpmsRpc::Bcma.
    # Registered under PSB GUI CONTEXT - USER, BCMA's client context.
    DataMapper.define(:bcma_coversheet) do |m|
      m.rpc "PSB COVERSHEET1"
      m.context "PSB GUI CONTEXT - USER"
    end

    # ========================================================================
    # AUTHENTICATION (XUS*)
    # ========================================================================

    # XUS GET USER INFO — authenticated user info. Response is line-based,
    # one value per line — not caret-delimited. The layout is USERINFO^XUSRB2's
    # RET() array (XUSRB2.m:25-35), confirmed against a built 9.0 image:
    #   [0] "1"                              → duz (:25)
    #   [1] "PROVIDER,TEST"                  → name, file 200 .01 (:29)
    #   [2] "Adam Adam"                      → display_name, $$NAME^XUSER (:30)
    #   [3] "7819^DEMO IHS CLINIC^8904"      → current_site, DUZ(2)^$$NS^XUAF4 (:31)
    #   [4] ""                               → title, file 3.1 name (:32)
    #   [5] ""                               → service/section, file 49 name (:33)
    #   [6] ""                               → DUZ("LANG") (:34)
    #   [7] "30"                             → DTIME, the user's timed-read (:35)
    # Line 7 was declared as a user-class pointer. It is DTIME; nothing in
    # this reply is a user class (#236).
    DataMapper.define(:user_info) do |m|
      m.rpc "XUS GET USER INFO"
      m.line_field 0, :duz,  :integer
      m.line_field 1, :name
      m.line_field 2, :display_name
      m.line_field 3, :current_site
      m.line_field 7, :dtime, :integer
    end

    # ========================================================================
    # HEALTH SUMMARY & REMINDERS (ORWRP*, ORQQPX*)
    # ========================================================================

    # ORQQPX REMINDERS LIST — the patient's cover-sheet reminders, REMIND^ORQQPX.
    # The build runs ORQQPX at OR*3.0*226 (the FOIA tree carries it at *190,
    # whose row is only the first four pieces). Its row (REMIND, the
    # `S ORY(ORJ)=` lines after `D MAIN^PXRM(ORPT,ORIEN,0)`) is the same as
    # AVAL^PXRMRPCA's (:reminders_applicable below):
    #   IEN^PRINT NAME^DUE DATE^LAST DONE^PRIORITY^DUE FLAG^DIALOG^^^^WIPE
    # - DUE DATE is kept raw: a FileMan date or "DUE NOW", "CNBD" and the like.
    # - LAST DONE is emptied when not a date.
    # - PRIORITY is #811.9 piece 10, default 2.
    # - DUE FLAG: 1 due, 3 error, 4 cannot be determined, 2 otherwise; a flag-2
    #   row leaves DUE DATE, LAST DONE and PRIORITY empty.
    # There is no status piece: the due flag and the due date carry it (#694).
    DataMapper.define(:reminders_list) do |m|
      m.rpc "ORQQPX REMINDERS LIST"
      m.field 0,  :ien,         :integer
      m.field 1,  :name
      m.field 2,  :due_date
      m.field 3,  :last_done,   :fileman_date
      m.field 4,  :priority,    :integer
      m.field 5,  :due_flag,    :integer
      m.field 6,  :dialog,      :boolean
      m.field 10, :dialog_wipe, :boolean
    end

    # ORQQPXRM REMINDERS APPLICABLE: the reminder engine's own evaluation of
    # a patient's cover-sheet reminders, the method RPMS has in place for
    # "which reminders apply, with status, due date and priority" (#238).
    # APPL^ORQQPXRM (ORQQPXRM.m:10-11) -> EVALCOVR^ORQQPX (ORQQPX.m:232-236):
    # GETLIST (the UNEVALUATED list, ORQQPX.m:225-231) then ALIST^PXRMRPCA
    # (the REMINDER EVALUATION path) -> AVAL (PXRMRPCA.m:49-82).
    # Params: ORPT (DFN), ORLOC (#44 hospital location; selects which
    # cover-sheet reminders are evaluated, REMLIST ORQQPX.m:185-206).
    # One row per reminder (PXRMRPCA.m:76 applicable, :80 not applicable):
    #   IEN^PRINT NAME^DUE DATE^LAST DONE^PRIORITY^DUE FLAG^DIALOG^^^^WIPE
    # - DUE DATE is kept RAW: a FileMan date, or the text "DUE NOW"
    #   (PXRMDATE.m:132), "CNBD" (:129), "DISABLED" (PXRM.m:62), or empty
    #   (PXRMDATE.m:119; PXRMOUTD.m:24,29; not-applicable rows).
    # - LAST DONE is emptied when not a date (PXRMRPCA.m:70).
    # - PRIORITY is #811.9 piece 10, default 2 (:72-74); empty on N/A rows.
    # - DUE FLAG: 0 applicable, 1 due, 2 not applicable, 3 error,
    #   4 cannot be determined (:56-67).
    # - DIALOG = $$DLG (:112-117); WIPE = $$DLGWIPE (:119-123).
    DataMapper.define(:reminders_applicable) do |m|
      m.rpc "ORQQPXRM REMINDERS APPLICABLE"
      m.field 0,  :ien,         :integer
      m.field 1,  :print_name
      m.field 2,  :due_date
      m.field 3,  :last_done,   :fileman_date
      m.field 4,  :priority,    :integer
      m.field 5,  :due_flag,    :integer
      m.field 6,  :dialog,      :boolean
      m.field 10, :dialog_wipe, :boolean
    end

    # ORQQPX REMINDER DETAIL — single reminder detail (text blob)
    DataMapper.define(:reminder_detail) do |m|
      m.rpc "ORQQPX REMINDER DETAIL"
      m.text_blob :detail_text
    end

    # ORQQPXRM REMINDER CATEGORIES — CATEGORY^ORQQPXRM(ORY,ORPT,ORLOC) ->
    # CATEGORY^PXRMRPCA (PXRMRPCA.m): the categories the PXRM CPRS LOOKUP
    # CATEGORIES parameter names at USR^LOC^SRV^DIV^SYS^PKG, each followed
    # by its CPRS reminders (GETLST^PXRMRPCA), as a tree:
    #   UNIQUE ID ^ C ^ CATEGORY NAME ^ PARENT ID ^
    #   UNIQUE ID ^ R ^ PRINT NAME ^ PARENT ID ^ REMINDER IEN ^ DIALOG (1/0)
    # "^Error: text" when the parameter read fails. Read by
    # Reminders.categories.
    DataMapper.define(:reminder_categories) do |m|
      m.rpc "ORQQPXRM REMINDER CATEGORIES"
      m.field 0, :id, :integer
    end

    # ORQQPXRM REMINDERS UNEVALUATED — LIST^ORQQPXRM(ORY,ORPT,ORLOC) ->
    # GETLIST^ORQQPX(.ORY,ORLOC): the cover-sheet reminders for the user's
    # location, service, division, system and package, not evaluated; one
    # REMINDER DEFINITION (#811.9) IEN per line. ORPT is not read.
    DataMapper.define(:reminders_unevaluated) do |m|
      m.rpc "ORQQPXRM REMINDERS UNEVALUATED"
      m.field 0, :ien, :integer
    end

    # ORQQPXRM EDUCATION SUMMARY — EDL^ORQQPXRM(ORY,OREM) -> EDL^PXRMRPCB:
    # the EDUCATION TOPICS (#9999999.09) among a reminder's findings, direct
    # or through a reminder term (#811.5):
    #   TOPIC IEN ^ NAME ^ PRINT NAME
    DataMapper.define(:reminder_education_topics) do |m|
      m.rpc "ORQQPXRM EDUCATION SUMMARY"
      m.field 0, :ien,        :integer
      m.field 1, :name
      m.field 2, :print_name
    end

    # ORQQPXRM REMINDER WEB — WEB^ORQQPXRM(ORY,ORREM) -> WEB^PXRMRPCA: the
    # reminder's own web sites (#811.9 multiple 50), then the general ones
    # (CLINICAL REMINDER PARAMETERS #800, multiple 1), each alphabetical:
    #   1 ^ UNIQUE ID ^ URL ^ TITLE
    #   2 ^ UNIQUE ID ^ DESCRIPTION LINE      (zero or more)
    # Read by Reminders.web_references.
    DataMapper.define(:reminder_web_references) do |m|
      m.rpc "ORQQPXRM REMINDER WEB"
      m.field 0, :line_type, :integer
    end

    # ========================================================================
    # CONSULTS (ORQQCN*)
    # ========================================================================

    # ORQQCN LIST — LIST^ORQQCN(ORY,ORPT,ORSDT,OREDT,ORSERV,ORSTATUS)
    # (ORQQCN.m:3) -> OER^GMRCSLM1 with GMRCOER=2 (GMRCSLM1.m:76-90):
    #   IEN ^ REQUEST DATE ^ STATUS ABBR ^ TO SERVICE ^ Consult|PROCEDURE ^
    #   "*" (significant findings) ^ TITLE ^ ORDER IEN ^ TYPE (C,P,M,I,R)
    # or "< PATIENT DOES NOT HAVE ANY CONSULTS/REQUESTS  ON FILE. >" (:93).
    # Read by Consult.for_patient.
    DataMapper.define(:consult_list) do |m|
      m.rpc "ORQQCN LIST"
      m.field 0, :ien, :integer
    end

    # ORQQCN GET CONSULT — GETCSLT^ORQQCN1(ORY,ORIEN,SHOWADD) (ORQQCN1.m:63):
    # line 0 the REQUEST/CONSULTATION (#123) zero node, piece 14 "DUZ;NAME";
    # then each linked result. "-1^Invalid consult" for an IEN not on file.
    # Read by Consult.find.
    DataMapper.define(:consult_record) do |m|
      m.rpc "ORQQCN GET CONSULT"
      m.field 0, :entered_at
    end

    # ORQQCN CANEDIT — CANEDIT^ORQQCN1(Y,GMRCO) (ORQQCN1.m:117):
    # $$EDRESOK^GMRCEDT2, "1" or "0^reason".
    DataMapper.define(:consult_resubmittable) do |m|
      m.rpc "ORQQCN CANEDIT"
      m.scalar :answer
    end

    # The consult dialog's reads, in OR CPRS GUI CHART.
    # DETAIL^ORQQCN -> DT^GMRCSLM2 with GMRCOER=2: the request's detail as
    # the Consults tab shows it, one text line per row; nothing for an IEN
    # not on file.
    DataMapper.define(:consult_detail) do |m|
      m.rpc "ORQQCN DETAIL"
      m.context "OR CPRS GUI CHART"
      m.scalar :line
    end

    # SVCSYN^ORQQCN2 -> GUI^GMRCASV1: the REQUEST SERVICES (#123.5) tree from
    # a service, IEN^NAME^PARENT^"+" when it has children^SERVICE USAGE,
    # then a synonym row per synonym (IEN^SYNONYM  <NAME>^^^S); each row
    # gains ^ORDERABLE ITEM (#101.43) when the service has one.
    # "-1^No services found" when the start is not on file.
    DataMapper.define(:consult_services) do |m|
      m.rpc "ORQQCN SVC W/SYNONYMS"
      m.context "OR CPRS GUI CHART"
      m.scalar :row
    end

    # PROVDX^ORQQCN2 -> $$PROVDX^GMRCUTL1: the service's PROVISIONAL DX
    # PROMPT (#123.5, 1.01) ^ PROVISIONAL DX INPUT (1.02), R and F when
    # unset; "^" for a service not on file.
    DataMapper.define(:consult_provisional_dx) do |m|
      m.rpc "ORQQCN PROVDX"
      m.context "OR CPRS GUI CHART"
      m.scalar :row
    end

    # PREREQ^ORQQCN2 -> PREREQ^GMRCUTL1: the service's PREREQUISITE
    # (#123.5, 125) text with its objects resolved for the patient
    # (BLRPLT^TIUSRVD); nothing when the service has none.
    DataMapper.define(:consult_prerequisites) do |m|
      m.rpc "ORQQCN2 GET PREREQUISITE"
      m.context "OR CPRS GUI CHART"
      m.scalar :line
    end

    # UNRSLVD^ORQQCN2: $$ANYPENDG^GMRCTIU (1 when the user may complete one
    # of the patient's unresolved requests) ^ the ORWOR SHOW CONSULTS
    # parameter.
    DataMapper.define(:consult_unresolved) do |m|
      m.rpc "ORQQCN UNRESOLVED"
      m.context "OR CPRS GUI CHART"
      m.scalar :row
    end

    # ========================================================================
    # LABORATORY (ORWLRR*)
    # ========================================================================

    # ORWLRR NEWOLD — NEWOLD^ORWLRR(ORY,DFN) -> NEWOLD^LR7OGMU: NEWEST^OLDEST,
    # the FileMan dates of the patient's newest and oldest LAB DATA (#63)
    # results; "^" when there is none.
    DataMapper.define(:lab_result_date_range) do |m|
      m.rpc "ORWLRR NEWOLD"
      m.field 0, :newest
    end

    # ORWLRR INTERIMG — INTERIMG^ORWLRR(ORY,DFN,DATE1,DIR,FORMAT) ->
    # INTERIMG^LR7OGM: one specimen from DATE1, DIR 1 older or -1 newer.
    # With FORMAT 1 a chemistry specimen is the header TEST COUNT^CH^
    # COLLECTED^SPECIMEN IEN^SPECIMEN^ACCESSION^PROVIDER (CH^LR7OGMC,
    # GRID^LR7OGMG), TEST COUNT rows TEST IEN^NAME^VALUE^FLAG^UNITS^RANGE
    # (LOINC piece 15), then report text. Nothing when the patient has no
    # lab data that way. Read by Lab.specimen.
    DataMapper.define(:lab_specimen) do |m|
      m.rpc "ORWLRR INTERIMG"
      m.field 0, :count
    end

    # ========================================================================
    # SCALAR / BOOLEAN RPCs
    # ========================================================================

    # ORWPT CWAD — patient CWAD flags (scalar). CWAD^ORWPT, formals Y,DFN,
    # option OR CPRS GUI CHART. Each letter present in the response
    # indicates: C=Crises, W=Warnings, A=Allergies, D=Advance Directives.
    # Empty string means none.
    DataMapper.define(:patient_cwad) do |m|
      m.rpc "ORWPT CWAD"
      m.scalar :cwad
    end

    # ORPRF HASFLG — active Patient Record Flags. HASFLG^ORPRF, formals ORY,PTDFN.
    # One row per flag: id^flag name^1 for a national (Category I) flag.
    DataMapper.define(:patient_record_flags) do |m|
      m.rpc "ORPRF HASFLG"
      m.field 0, :id
      m.field 1, :name
      m.field 2, :category
    end

    # ORWPT DIEDON — deceased check (FileMan date or "0")
    DataMapper.define(:patient_deceased) do |m|
      m.rpc "ORWPT DIEDON"
      m.scalar :deceased_date, :fileman_date
    end

    # ORWPT SELCHK — sensitive record check ("1" if sensitive)
    DataMapper.define(:patient_sensitive) do |m|
      m.rpc "ORWPT SELCHK"
      m.scalar :sensitive, :boolean
    end

    # ORWU HASKEY — security key check
    DataMapper.define(:user_has_key) do |m|
      m.rpc "ORWU HASKEY"
      m.scalar :has_key, :boolean
    end

    # ORWU NPHASKEY — does person NP hold KEY: NPHASKEY^ORWU(VAL,NP,KEY),
    # ''$D(^XUSEC(KEY,NP)). ORWU HASKEY takes the key only and answers for
    # the signed-on DUZ; sending it a DUZ too is %YDB-E-ACTLSTTOOLONG (#296).
    DataMapper.define(:person_has_key) do |m|
      m.rpc "ORWU NPHASKEY"
      m.scalar :has_key, :boolean
    end

    # ========================================================================
    # LINE-BASED RESPONSES
    # ========================================================================

    # XUS SIGNON SETUP — signon setup (returns "OK" or error)
    DataMapper.define(:signon_setup) do |m|
      m.rpc "XUS SIGNON SETUP"
      m.scalar :status, :string
    end

    # XUS AV CODE — authentication result, one value per line. The reply is
    # VALIDAV^XUSRB's RET() array (XUSRB.m:9-11, :16, :40, :85-87):
    #   RET(0)=DUZ (0 on failure)
    #   RET(1)=XUM — 0 ok; 1 can't sign on (inhibited logons, three-strike lock)
    #   RET(2)=VCCH — verify code needs changing
    #   RET(3)=message — $$TXT^XUS3(XUMSG), "" on success
    #   RET(4)=0
    #   RET(5)=post-sign-on message COUNT: 0 at entry (:16); set to the number
    #          of XUTEXT lines in POST (:86), zeroed when $$SHOWPOST is off (:87)
    #   RET(5+n)=the message lines themselves (:86)
    #   RET(RET(5)+6)=number of divisions the user must choose from (:11)
    # Line 5 used to be declared as a user class. No line of this reply is one
    # (#236); the user class is ORWU USERINFO's USRCLS — see :practitioner_info.
    DataMapper.define(:av_code) do |m|
      m.rpc "XUS AV CODE"
      m.line_field 0, :duz, :integer
      # RAW, not :integer: " ".to_i == 0, so integer coercion read a
      # whitespace-only error line as a zero-error SUCCESS. The consumer
      # (Authentication#parse_auth_response) requires this line to be
      # actually numeric before it converts.
      m.line_field 1, :error_code
      m.line_field 2, :verify_needs_change, :integer
      m.line_field 3, :message
      m.line_field 5, :post_signon_message_count, :integer
    end

    # XUS CVC — CVC verification
    DataMapper.define(:cvc_verify) do |m|
      m.rpc "XUS CVC"
      m.line_field 0, :result_code, :integer
    end

    # ========================================================================
    # TEXT BLOB RESPONSES (free text reports)
    # ========================================================================

    # ORWRP REPORT TEXT — health summary report text
    DataMapper.define(:report_text) do |m|
      m.rpc "ORWRP REPORT TEXT"
      m.text_blob :report_text
    end

    # ========================================================================
    # CLINICAL DETAIL (single-record GET RPCs)
    # ========================================================================

    # ORQQPS DETAIL — medication detail (text blob)
    DataMapper.define(:medication_detail) do |m|
      m.rpc "ORQQPS DETAIL"
      m.text_blob :detail_text
    end

    # ========================================================================
    # TIU NOTE TEMPLATES (TIU TEMPLATE*)
    # ========================================================================
    # Templates form a tree (roots -> items). GETROOTS and GETITEMS rows are
    # NODEDATA^TIUSRVT (TIUSRVT.m:104-109), whose pieces TIUSRVT.m:4-29
    # list: IEN^TYPE^STATUS^NAME^EXCLUDE FROM GROUP BOILERPLATE^BLANK
    # LINES^PERSONAL OWNER^HAS CHILDREN (0 none, 1 active, 2 inactive,
    # 3 both)^... A GETITEMS row names no parent: it is a child of the
    # TIUDA asked about (#219).

    DataMapper.define(:template_roots) do |m|
      m.rpc "TIU TEMPLATE GETROOTS"
      m.field 0, :ien, :integer
      m.field 1, :type
      m.field 2, :status
      m.field 3, :name
      m.field 4, :exclude_from_group_boilerplate
      m.field 5, :blank_lines, :integer
      m.field 6, :personal_owner_duz
      m.field 7, :has_children, :integer
    end

    DataMapper.define(:template_items) do |m|
      m.rpc "TIU TEMPLATE GETITEMS"
      m.field 0, :ien, :integer
      m.field 1, :type
      m.field 2, :status
      m.field 3, :name
      m.field 4, :exclude_from_group_boilerplate
      m.field 5, :blank_lines, :integer
      m.field 6, :personal_owner_duz
      m.field 7, :has_children, :integer
    end

    # GETBOIL(TIUY,TIUDA)^TIUSRVT (TIUSRVT.m:55): the template's
    # UNEXPANDED boilerplate, one line per node.
    DataMapper.define(:template_boilerplate) do |m|
      m.rpc "TIU TEMPLATE GETBOIL"
      m.text_blob :body
    end

    DataMapper.define(:template_text) do |m|
      m.rpc "TIU TEMPLATE GETTEXT"
      m.text_blob :body
    end

    DataMapper.define(:template_access_level) do |m|
      m.rpc "TIU TEMPLATE ACCESS LEVEL"
      m.scalar :level
    end

    # ========================================================================
    # TIU PROGRESS NOTES (TIU*)
    # ========================================================================
    # Every reply below is a status string the API reads, not a boolean:
    # LOCK answers 0 when it HOLDS the lock and "1^message" when it does
    # not (TIUSRVP.m:211-212), the reverse of a :boolean read (#219).

    # MAKE(SUCCESS,DFN,TITLE,VDT,VLOC,VSIT,...)^TIUSRVP (TIUSRVP.m:7):
    # the new note IEN, or "0^message".
    DataMapper.define(:tiu_create_record) do |m|
      m.rpc "TIU CREATE RECORD"
      m.scalar :note_ien
    end

    # CONTEXT(TIUY,CLASS,CONTEXT,DFN,...)^TIUSRVLO (TIUSRVLO.m:16). Each
    # row is DA_U_$$RESOLVE(DA) (TIUSRVLO.m:94); RESOLVE builds
    # DOC^EDT^PT^AUT^LOC^STATUS^TIUADT^TIUDDT^... (TIUSRVLO.m:197), AUT
    # being DUZ;SIGNATURE NAME;NAME (TIUSRVLO.m:195). The API splits it.
    DataMapper.define(:tiu_documents_by_context) do |m|
      m.rpc "TIU DOCUMENTS BY CONTEXT"
      m.field 0, :ien, :integer
      m.field 1, :title
      m.field 2, :datetime, :fileman_datetime
      m.field 3, :patient
      m.field 4, :author
      m.field 5, :location
      m.field 6, :status
      m.field 7, :visit
      m.field 8, :discharge
    end

    DataMapper.define(:tiu_get_record_text) do |m|
      m.rpc "TIU GET RECORD TEXT"
      m.text_blob :body
    end

    # CANDO(TIUY,TIUDA,TIUACT)^TIUSRVA (TIUSRVA.m:20): 1, or "0^reason".
    DataMapper.define(:tiu_authorization) do |m|
      m.rpc "TIU AUTHORIZATION"
      m.scalar :result
    end

    # The note-title reads the note editor makes, in OR CPRS GUI CHART only.
    # GETTITLE^TIUSRVA: piece 1 of the note's zero node, a #8925.1 IEN, 0 for
    # a note not on file.
    DataMapper.define(:tiu_document_title) do |m|
      m.rpc "TIU GET DOCUMENT TITLE"
      m.context "OR CPRS GUI CHART"
      m.scalar :title_ien
    end

    # GETPNAME^TIUSRVP1 -> $$PNAME^TIULC1: the title's print name, empty for
    # a title not on file.
    DataMapper.define(:tiu_title_print_name) do |m|
      m.rpc "TIU GET PRINT NAME"
      m.context "OR CPRS GUI CHART"
      m.scalar :print_name
    end

    # ISCNSLT^TIUCNSLT: 1 when the title is under the CONSULTS class, else 0.
    DataMapper.define(:tiu_title_is_consult) do |m|
      m.rpc "TIU IS THIS A CONSULT?"
      m.context "OR CPRS GUI CHART"
      m.scalar :consult
    end

    # ISPRFTTL^TIUPRF2: 1 when the title's parent is PATIENT RECORD FLAG CAT I
    # or CAT II, else 0.
    DataMapper.define(:tiu_title_is_record_flag) do |m|
      m.rpc "TIU ISPRF"
      m.context "OR CPRS GUI CHART"
      m.scalar :record_flag
    end

    # REQCOS(TIUY,TIUTYP,TIUDA,TIUSER,TIUDT)^TIUSRVA -> $$REQCOSIG^TIULP: 1
    # when a note of the title needs a cosigner for the user on the date,
    # else 0. A blank TIUSER is the signed-on DUZ; a blank date is today.
    DataMapper.define(:tiu_requires_cosignature) do |m|
      m.rpc "TIU REQUIRES COSIGNATURE"
      m.context "OR CPRS GUI CHART"
      m.scalar :required
    end

    # The checks the note editor makes before it signs a note, in OR CPRS GUI
    # CHART only. CHKTXT^ORWTIU (ORWTIU.m:79-81): '$$EMPTYDOC^TIULF, 1 when
    # the note has text, 0 when it has none or is not on file.
    DataMapper.define(:tiu_note_has_text) do |m|
      m.rpc "ORWTIU CHKTXT"
      m.context "OR CPRS GUI CHART"
      m.scalar :has_text
    end

    # GET1405^TIUSRVR (TIUSRVR.m:85-96): the note's (or its parent's)
    # REQUEST (#1405), a variable pointer such as "12;GMR(123,", or
    # "-1^reason" when there is none or the note is not on file.
    DataMapper.define(:tiu_note_request) do |m|
      m.rpc "TIU GET REQUEST"
      m.context "OR CPRS GUI CHART"
      m.scalar :request
    end

    # CANATTCH^TIUSRVA (TIUSRVA.m:101-117): 1 when the note may be attached
    # to an interdisciplinary note, else "0^reason" or "-1^reason".
    DataMapper.define(:tiu_id_can_attach) do |m|
      m.rpc "TIU ID CAN ATTACH"
      m.context "OR CPRS GUI CHART"
      m.scalar :answer
    end

    # CANRCV^TIUSRVA (TIUSRVA.m:118-120) -> $$CANDO^TIULP(TIUDA,"ATTACH ID
    # ENTRY"): 1 when the note may receive an interdisciplinary entry, else
    # "0^reason".
    DataMapper.define(:tiu_id_can_receive) do |m|
      m.rpc "TIU ID CAN RECEIVE"
      m.context "OR CPRS GUI CHART"
      m.scalar :answer
    end

    # LONGLIST^TIUSRVD (TIUSRVD.m:166-176): up to 44 titles of a class from
    # the "ACL" index, IEN^NAME, each one the user may enter and pick.
    DataMapper.define(:tiu_long_list_of_titles) do |m|
      m.rpc "TIU LONG LIST OF TITLES"
      m.context "OR CPRS GUI CHART"
      m.field 0, :ien, :integer
      m.field 1, :name
    end

    # The date, name and site reads VueCentric makes around a chart and an
    # order, in OR CPRS GUI CHART. DT^ORWD (ORWD.m:4-6): ^%DT with %DT "TS";
    # -1 for a string it rejects.
    DataMapper.define(:orwd_datetime) do |m|
      m.rpc "ORWD DT"
      m.context "OR CPRS GUI CHART"
      m.scalar :datetime
    end

    # VALDT^ORWU (ORWU.m:9-11): ^%DT with the caller's %DT, "TX" when none; -1
    # for a string it rejects.
    DataMapper.define(:orwu_valid_datetime) do |m|
      m.rpc "ORWU VALDT"
      m.context "OR CPRS GUI CHART"
      m.scalar :datetime
    end

    # EXTNAME^ORWU (ORWU.m:163-167): piece 1 of the entry's zero node, through
    # the file's global root (^DIC(file,0,"GL")); empty when there is none.
    DataMapper.define(:orwu_external_name) do |m|
      m.rpc "ORWU EXTNAME"
      m.context "OR CPRS GUI CHART"
      m.scalar :name
    end

    # ANYTIME^ORWPCE2 (ORWPCE2.m:126-131): the ORWPCE ANYTIME ENCOUNTERS
    # parameter for the user, service, division or system; 1 when set, else
    # the parameter's value (0, or empty when unset).
    DataMapper.define(:pce_anytime_encounters) do |m|
      m.rpc "ORWPCE ANYTIME"
      m.context "OR CPRS GUI CHART"
      m.scalar :anytime
    end

    # PKIUSE(RETURN,PRV)^ORWOR, as the IHS EPCS change carries it: 1 when the
    # provider (DUZ when none is sent) is on #100.7's C index and has a
    # certificate thumbprint (#200 9999999.2), else 0.
    DataMapper.define(:orwor_pki_use) do |m|
      m.rpc "ORWOR PKIUSE"
      m.context "OR CPRS GUI CHART"
      m.scalar :pki_use
    end

    # PKISITE^ORWOR, as the IHS EPCS change carries it: 1 when Kernel and
    # Pharmacy carry PKI and the site's #100.7 entry has piece 2 set, else 0.
    DataMapper.define(:orwor_pki_site) do |m|
      m.rpc "ORWOR PKISITE"
      m.context "OR CPRS GUI CHART"
      m.scalar :pki_site
    end

    # PFSSACTV^ORWPFSS (ORWPFSS.m:9-): 1 when PFSS is active and an order
    # carries its visit string, else 0. The IHS build answers 0 whenever IB
    # patch 286 is in (an IHS/MSC change in the routine).
    DataMapper.define(:orwpfss_active) do |m|
      m.rpc "ORWPFSS IS PFSS ACTIVE?"
      m.context "OR CPRS GUI CHART"
      m.scalar :active
    end

    # The checks VueCentric's medication dialog makes while a provider writes a
    # prescription, in OR CPRS GUI CHART. VALSCH^ORWDPS33: 1 when the pharmacy
    # accepts the schedule for the package type (I inpatient, O outpatient), 0
    # when not, -1 when the pharmacy routine is not there.
    DataMapper.define(:medication_valid_schedule) do |m|
      m.rpc "ORWDPS32 VALSCH"
      m.context "OR CPRS GUI CHART"
      m.scalar :valid
    end

    # VALQTY^ORWDPS33 (the IHS input transform of #52 field 7): 1 when the
    # quantity is a positive number of at most 8 digits and 3 decimals, else 0.
    DataMapper.define(:medication_valid_quantity) do |m|
      m.rpc "ORWDPS32 VALQTY"
      m.context "OR CPRS GUI CHART"
      m.scalar :valid
    end

    # AUTH^ORWDPS32: 0 when the provider may write medication orders, else
    # "1^reason" (not authorized in NEW PERSON's PS node, or an OREMAS key
    # holder the site does not let order medications).
    DataMapper.define(:medication_prescriber_authorization) do |m|
      m.rpc "ORWDPS32 AUTH"
      m.context "OR CPRS GUI CHART"
      m.scalar :answer
    end

    # DRUGMSG^ORWDPS33 -> $$ENDCM^PSJORUTL: a DRUG (#50) entry's MESSAGE
    # (101) and node 5 piece 1, SPECIAL HANDLING (205) in the release's DD,
    # as MESSAGE^SPECIAL HANDLING ("^" for neither).
    DataMapper.define(:medication_drug_message) do |m|
      m.rpc "ORWDPS32 DRUGMSG"
      m.context "OR CPRS GUI CHART"
      m.scalar :message
    end

    # FAILDEA^ORWDPS1: 1 when the DEA check fails for the provider and the
    # orderable item, else 0 (0 at once for an item that is not a pharmacy
    # one, or a site without PKI).
    DataMapper.define(:medication_dea_check) do |m|
      m.rpc "ORWDPS1 FAILDEA"
      m.context "OR CPRS GUI CHART"
      m.scalar :fails
    end

    # MAXREF^ORWDPS2 -> MAX^PSOSIGDS: the maximum number of refills for the
    # patient, drug, days supply and item.
    DataMapper.define(:medication_max_refills) do |m|
      m.rpc "ORWDPS2 MAXREF"
      m.context "OR CPRS GUI CHART"
      m.scalar :max
    end

    # ISACTOI^ORWDXA: nothing for an orderable item (#101.43) that may be
    # ordered, "<name> has been inactivated and may not be ordered anymore."
    # for one past its INACTIVATED date.
    DataMapper.define(:order_orderable_item_inactive) do |m|
      m.rpc "ORWDXA ISACTOI"
      m.context "OR CPRS GUI CHART"
      m.scalar :message
    end

    # DLGIEN^OREVNTX1: an ORDER DIALOG (#101.41) IEN from its B index; nothing
    # for a name not on file.
    DataMapper.define(:order_dialog_ien) do |m|
      m.rpc "OREVNTX1 DLGIEN"
      m.context "OR CPRS GUI CHART"
      m.scalar :ien
    end

    # ISIVQO^ORIMO: 1 when the dialog is a quick order (TYPE Q) of the IV RX
    # display group, else 0.
    DataMapper.define(:order_dialog_iv_quick_order) do |m|
      m.rpc "ORIMO ISIVQO"
      m.context "OR CPRS GUI CHART"
      m.scalar :iv
    end

    # SCHALL^ORWDPS1 -> SCHED^PSS51P1: the ADMINISTRATION SCHEDULE (#51.1)
    # entries for the location's ward, NAME^OUTPATIENT EXPANSION^TYPE^...
    DataMapper.define(:medication_schedules) do |m|
      m.rpc "ORWDPS1 SCHALL"
      m.context "OR CPRS GUI CHART"
      m.field 0, :name
      m.field 1, :expansion
      m.field 2, :type
    end

    # The encounter, dosing, order and note-title reads VueCentric makes
    # around a visit, a prescription and a note, in OR CPRS GUI CHART.
    # HASCPT^ORWPCE2: ITEM=0 or ITEM=1, one row per item sent, 1 when the
    # item's PCE CODE MAPPING (#811.1) names a CPT.
    DataMapper.define(:pce_has_cpt) do |m|
      m.rpc "ORWPCE HASCPT"
      m.context "OR CPRS GUI CHART"
      m.scalar :row
    end

    # GETSET^ORWPCE2 -> FIELD^DID: a field's set of codes, CODE^Text, with
    # "@^(None selected)" first when asked for.
    DataMapper.define(:pce_set_of_codes) do |m|
      m.rpc "ORWPCE GET SET OF CODES"
      m.context "OR CPRS GUI CHART"
      m.field 0, :code
      m.field 1, :text
    end

    # DFLTSPLY^ORWDPS1 -> DSUP^PSOSIGDS: the default days supply for the
    # doses; nothing when the pharmacy names none.
    DataMapper.define(:medication_default_days_supply) do |m|
      m.rpc "ORWDPS1 DFLTSPLY"
      m.context "OR CPRS GUI CHART"
      m.scalar :days
    end

    # DAY2QTY^ORWDPS2 -> QTYX^PSOSIG: the quantity a days supply of the doses
    # takes; nothing when the pharmacy cannot work it out.
    DataMapper.define(:medication_quantity_for_days) do |m|
      m.rpc "ORWDPS2 DAY2QTY"
      m.context "OR CPRS GUI CHART"
      m.scalar :quantity
    end

    # CSVALUE^ORDEA: 1 when the order's orderable item is a controlled
    # substance for its pharmacy package, else 0.
    DataMapper.define(:order_controlled_substance) do |m|
      m.rpc "ORDEA CSVALUE"
      m.context "OR CPRS GUI CHART"
      m.scalar :controlled
    end

    # The order signing and event reads, in OR CPRS GUI CHART.
    # DEATEXT^ORDEA: the OR DEA TEXT parameter (SYS), one line each.
    DataMapper.define(:order_dea_text) do |m|
      m.rpc "ORDEA DEATEXT"
      m.context "OR CPRS GUI CHART"
      m.scalar :line
    end

    # SIGINFO^ORDEA: what the signature dialog shows for controlled
    # substance orders: the patient's name, "Date of Issuance: ", "Provider: ",
    # the user's institution's address lines, then "DEA: " (and "  DEA X: ").
    DataMapper.define(:order_dea_signing_info) do |m|
      m.rpc "ORDEA SIGINFO"
      m.context "OR CPRS GUI CHART"
      m.scalar :line
    end

    # GETBYIFN^ORWORR: one order's "~IFN;ACT^..." header and "t" text lines,
    # as GET4LST answers each order.
    DataMapper.define(:order_by_ifn) do |m|
      m.rpc "ORWORR GETBYIFN"
      m.context "OR CPRS GUI CHART"
      m.scalar :line
    end

    # ODPTEVID^OREVNTX1: the order's PATIENT EVENT (#100.2), its #100 piece
    # 17; nothing when it has none.
    DataMapper.define(:order_patient_event) do |m|
      m.rpc "OREVNTX1 ODPTEVID"
      m.context "OR CPRS GUI CHART"
      m.scalar :event
    end

    # GTEVT^OREVNTX1: a PATIENT EVENT's OE/RR RELEASE EVENT (#100.5), as
    # TYPE^EVENT^NAME^DISPLAY TEXT^DIALOG; nothing for an event not on file.
    DataMapper.define(:order_event) do |m|
      m.rpc "OREVNTX1 GTEVT"
      m.context "OR CPRS GUI CHART"
      m.scalar :row
    end

    # The order action reads, in OR CPRS GUI CHART.
    # VALID^ORWDXA -> $$VALID^ORCACT0: nothing when the action may be taken
    # on the order ("IFN" or "IFN;ACT"), else the routine's reason. ORNP, the
    # provider, is read only for a renewal of an IV order (AUTH^ORWDPS32).
    DataMapper.define(:order_action_valid) do |m|
      m.rpc "ORWDXA VALID"
      m.context "OR CPRS GUI CHART"
      m.scalar :error
    end

    # SIG4ONE^ORWD1: 1 when the order requires a signature (#100 node 0
    # piece 16), else 0.
    DataMapper.define(:order_signature_required) do |m|
      m.rpc "ORWD1 SIG4ONE"
      m.context "OR CPRS GUI CHART"
      m.scalar :required
    end

    # DCREQIEN^ORWDXA: the ORDER REASON (#100.03) whose synonym is REQ,
    # Requesting Physician Cancelled; nothing when none is on file.
    DataMapper.define(:order_requesting_physician_cancelled_reason) do |m|
      m.rpc "ORWDXA DCREQIEN"
      m.context "OR CPRS GUI CHART"
      m.scalar :ien
    end

    # The signing dialog's print and order check reads, in OR CPRS GUI CHART.
    # DEVINFO^ORWD2(LST,LOC,NATR,ORDERS): line 0 the four prompt flags (chart,
    # label, requisition, work copy: * no print, 0 auto, 1 prompt with device,
    # 2 prompt only) then each one's default device as IEN;NAME; then one
    # line per order, ORIFN;ACT^chart^label^requisition^service^work, each 1
    # or empty. ORDERS(n) is ORIFN;ACT^R|S (released, signed).
    DataMapper.define(:order_print_device_info) do |m|
      m.rpc "ORWD2 DEVINFO"
      m.context "OR CPRS GUI CHART"
      m.field 0, :prompts
    end

    # DISPLAY^ORWDXC -> EN^ORKCHK in DISPLAY mode: the text of each order
    # check a dialog for a filler (LR, PSO, ...) shows when it opens.
    DataMapper.define(:order_display_checks) do |m|
      m.rpc "ORWDXC DISPLAY"
      m.context "OR CPRS GUI CHART"
      m.field 0, :text
    end

    # SESSION^ORWDXC -> SESSION^ORCHECK: the order checks of the new orders
    # (ORIFN;1) being released, each unreleased or delayed one, as CHK2LST
    # rows ORIFN;ACT^CHECK IEN^DANGER LEVEL^TEXT.
    DataMapper.define(:order_session_checks) do |m|
      m.rpc "ORWDXC SESSION"
      m.context "OR CPRS GUI CHART"
      m.field 0, :order_id
    end

    # PERSLIST^TIUSRVD: the user's PERSONAL DOCUMENT TYPE LIST (#8925.98) for
    # a class, iTITLE^NAME rows, then dTITLE^NAME for the user's default.
    DataMapper.define(:tiu_personal_title_list) do |m|
      m.rpc "TIU PERSONAL TITLE LIST"
      m.context "OR CPRS GUI CHART"
      m.scalar :row
    end

    # DOCPARM^TIUSRVP1 -> DOCPRM^TIULC1: the TIU DOCUMENT PARAMETERS
    # (#8925.95) zero node the title inherits, then its USERS REQUIRING
    # COSIGNATURE (#8925.955) as USR CLASS (#8930) IENs joined by ^.
    DataMapper.define(:tiu_document_parameters) do |m|
      m.rpc "TIU GET DOCUMENT PARAMETERS"
      m.context "OR CPRS GUI CHART"
      m.scalar :row
    end

    # The patient and visit setup reads VueCentric makes as it opens a chart,
    # an encounter or a note, in OR CPRS GUI CHART.
    # IMOLOC^ORIMO: 0 or more when the location is authorized for inpatient
    # medications in a clinic (IMO); -1 without PSJ*5.0*111; -3 otherwise
    # (the IHS change reads a clinic's ADMINISTER INPATIENT MEDS?, #44 2802).
    DataMapper.define(:location_imo_authorized) do |m|
      m.rpc "ORIMO IMOLOC"
      m.context "OR CPRS GUI CHART"
      m.scalar :answer
    end

    # GUIMTD^DPTLK6: 1, MEANS TEST REQUIRED and the division's message when
    # the patient needs a means test and the user's division displays it;
    # 0 when not; -1 for no patient or a user division with no MEDICAL
    # CENTER DIVISION (#40.8).
    DataMapper.define(:dg_means_test_message) do |m|
      m.rpc "DG CHK PAT/DIV MEANS TEST"
      m.context "OR CPRS GUI CHART"
      m.scalar :line
    end

    # VISIT^ORWPCE -> GETLST^IBDF18A, DG SELECT VISIT TYPE CPT PROCEDURES:
    # the count, then ^GROUP header rows and CPT^TEXT rows from the clinic's
    # encounter form selection list.
    DataMapper.define(:encounter_visit_types) do |m|
      m.rpc "ORWPCE VISIT"
      m.context "OR CPRS GUI CHART"
      m.scalar :line
    end

    # FACLIST^ORWCIRN: the patient's remote treating facilities,
    # STATION^NAME^^LAST SEEN^1 rows, or one -1^reason row when remote data
    # is not available (no CIRN MPI, no remote data view, or the ORWRP CIRN
    # REMOTE DATA ALLOW parameter off).
    DataMapper.define(:patient_remote_facilities) do |m|
      m.rpc "ORWCIRN FACLIST"
      m.context "OR CPRS GUI CHART"
      m.scalar :line
    end

    # TIUVISIT^TIUSRVA: 1 when the title allows one note per visit (TIU
    # DOCUMENT PARAMETERS .1 is 0) and the patient has one on the visit,
    # else 0.
    DataMapper.define(:tiu_one_visit_note) do |m|
      m.rpc "TIU ONE VISIT NOTE?"
      m.context "OR CPRS GUI CHART"
      m.scalar :answer
    end

    # SAVED^TIUSRVP1: 1 when the note was committed, or 0^reason when its
    # author, transcriber or expected cosigner was disconnected while
    # editing it (the "ASAVE" index of #8925).
    DataMapper.define(:tiu_was_saved) do |m|
      m.rpc "TIU WAS THIS SAVED?"
      m.context "OR CPRS GUI CHART"
      m.scalar :answer
    end

    # LOCK(ERR,TIUDA)^TIUSRVP (TIUSRVP.m:210-212): 0 = locked,
    # "1^ Another session has this record locked." = not.
    DataMapper.define(:tiu_lock_record) do |m|
      m.rpc "TIU LOCK RECORD"
      m.scalar :result
    end

    # UNLOCK(ERR,TIUDA)^TIUSRVP (TIUSRVP.m:214-215): always 0.
    DataMapper.define(:tiu_unlock_record) do |m|
      m.rpc "TIU UNLOCK RECORD"
      m.scalar :result
    end

    # SETTEXT(TIUY,TIUDA,TIUX,SUPPRESS)^TIUSRVPT (TIUSRVPT.m:7):
    # TIUDA^PAGE^PAGES, or "0^0^0^message" (TIUSRVPT.m:10, 14, 38).
    DataMapper.define(:tiu_set_document_text) do |m|
      m.rpc "TIU SET DOCUMENT TEXT"
      m.scalar :result
    end

    # ========================================================================
    # E-SIGNATURE (ORWU VALIDSIG, TIU SIGN RECORD, TIU DELETE RECORD)
    # Wire shapes verified against the M source (ORWU / TIUSRVP / TIUSRVA)
    # and the RPC registry (file 8994); see RpmsRpc::ESignature for the
    # full contract. Encrypted params are built by the API layer.
    # ========================================================================

    # VALIDSIG(ESOK,X)^ORWU — one param: XWB-encrypted signature code.
    DataMapper.define(:tiu_valid_signature) do |m|
      m.rpc "ORWU VALIDSIG"
      m.scalar :valid, :boolean
    end

    # SIGN(ERR,TIUDA,TIUX)^TIUSRVP — params: note IEN, encrypted sig code.
    DataMapper.define(:tiu_sign_record) do |m|
      m.rpc "TIU SIGN RECORD"
      m.scalar :result
    end

    # DELETE(ERR,TIUDA,TIURSN,OVRRIDE)^TIUSRVP — params: note IEN,
    # deletion reason, override flag.
    DataMapper.define(:tiu_delete_record) do |m|
      m.rpc "TIU DELETE RECORD"
      m.scalar :result
    end

    # WHATACT(TIUY,TIUDA)^TIUSRVA — one param (note IEN); the user is the
    # session DUZ. Returns "SIGNATURE"/"COSIGNATURE" (empty = no role);
    # mapped to a symbol by the API.
    DataMapper.define(:tiu_which_signature_action) do |m|
      m.rpc "TIU WHICH SIGNATURE ACTION"
      m.scalar :action
    end

    # ========================================================================
    # ORDERS (ORWOR*, ORWORR*)
    # ========================================================================
    # Layouts and formals from FOIA ORWOR.m / ORWORR.m / ORWORR1.m (#220).

    # UNSIGN(LST,ORVP,HAVE) (ORWOR.m:114): ORVP is the patient DFN, the user
    # is the session DUZ (ORWOR.m:116,126). One piece per row, IFN_";"_ACT
    # (ORWOR.m:127); Order.unsigned_for_patient splits the action off.
    DataMapper.define(:orders_unsigned) do |m|
      m.rpc "ORWOR UNSIGN"
      m.field 0, :order_id
    end

    # ORWORDG IEN — IEN^ORWORDG(VAL,X) (ORWORDG.m:54): the DISPLAY GROUP
    # (#100.98) IEN for a name, from its B index; "" when none.
    DataMapper.define(:order_display_group_ien) do |m|
      m.rpc "ORWORDG IEN"
      m.scalar :ien
    end

    # OREVNTX PAT — PAT^OREVNTX(ORY,DFN): the patient's waiting delayed-order
    # events, a count line then PATIENT EVENT (#100.2) IEN ^ "Delayed <event>".
    # Read by Order.delayed_events.
    DataMapper.define(:order_delayed_events) do |m|
      m.rpc "OREVNTX PAT"
      m.field 0, :event_ien, :integer
    end

    # ORWORR GET4LST — GET4V11^ORWORR(LST,TXTVW,ORYD,IFNLST) -> GETFLDS: per
    # order "~IFN;ACT^Grp^OrdTm^Strt^Stop^Sts^Sig^Nrs^Clk^PrvID^PrvNam^Act^
    # Flagged^DCType^ChartRev^DEA^^DigSig^LOC" then "t" text lines. Read by
    # Order.details.
    DataMapper.define(:order_details) do |m|
      m.rpc "ORWORR GET4LST"
      m.field 0, :order_id
    end

    # ORWDXC ON — ON^ORWDXC(VAL) (ORWDXC.m:4): "E" when order checking is
    # enabled (ORK SYSTEM ENABLE/DISABLE at DIV^SYS^PKG), otherwise "D".
    DataMapper.define(:order_checking_state) do |m|
      m.rpc "ORWDXC ON"
      m.scalar :state
    end

    # AGET(REF,DFN,FILTER,GROUPS,DTFROM,DTTHRU,EVENT) (ORWORR.m:25). GET1^ORWORR1
    # writes IFN;ACT^DGrp^ActTm^PtEvtID^EvtName (ORWORR1.m:11) under a .1
    # header TOT^TXTVW^ORYD (ORWORR1.m:13) that Order.list drops. Order text
    # is not in this reply. Piece 1 is read twice: whole as :order_id, and
    # its leading IFN as :ien.
    DataMapper.define(:orders_list) do |m|
      m.rpc "ORWORR AGET"
      m.field 0, :order_id
      m.field 0, :ien, :integer
      m.field 1, :display_group_ien, :integer
      m.field 2, :action_datetime, :fileman_datetime
      m.field 3, :event_ien, :integer
      m.field 4, :event_name
    end

    # ORWOR VWGET and ORWORR GET4LST are referenced in the issue trace
    # alongside AGET. AGET alone is sufficient for the symbolic
    # "list a patient's orders under a filter" contract this module
    # exposes — the two-step VWGET->AGET pattern is a desktop-client
    # optimization that can be added when a real engine consumer needs
    # the cached view spec or per-group detail. Not modeling speculatively.

    # ORWOR RESULT — result text for a single order IEN. Word-processing
    # shape (global array): the gateway returns a multi-line blob.
    DataMapper.define(:order_result) do |m|
      m.rpc "ORWOR RESULT"
      m.text_blob :result_text
    end

    # RESHIST(REF,DFN,ORID,ID) (ORWOR.m:36): the formals of RESULT, and a
    # display report in ^TMP("ORXPND",$J,n,0) (ORWOR.m:42, ORWOR2.m:14) --
    # formatted text, not typed rows.
    DataMapper.define(:order_result_history) do |m|
      m.rpc "ORWOR RESULT HISTORY"
      m.text_blob :history_text
    end

    # ACTXT(ORY,ORIFN) (ORWOR.m:139): one actual, IFN;ACT. ACT^ORQ20 writes
    # each later action's activity lines into ^TMP("ORACTXT",$J,n).
    DataMapper.define(:order_action_text) do |m|
      m.rpc "ORWOR ACTION TEXT"
      m.text_blob :action_text
    end

    # EXPIRED(ORY) (ORWOR.m:147): no parameter; NOW less the ORWOR EXPIRED
    # ORDERS hours, the FileMan date/time to start a search for expired
    # orders from (ORWOR.m:149-150). It says nothing about any one order.
    DataMapper.define(:order_expired) do |m|
      m.rpc "ORWOR EXPIRED"
      m.scalar :search_start, :fileman_datetime
    end

    # SHEETS(LST,ORVP) (ORWOR.m:91): rows "TYPE;ID^label" -- C;O current
    # view, A;<ts> / A;-1 admit, T;<ts> / T;-1 transfer, D;0 discharge
    # (ORWOR.m:97-105). Piece 1 is a composite id, kept whole; Order splits it.
    DataMapper.define(:order_sheets) do |m|
      m.rpc "ORWOR SHEETS"
      m.field 0, :sheet_id
      m.field 1, :label
    end

    # TSALL(LST) (ORWOR.m:44-46): the site's active treating specialties,
    # file 45.7, not order sheets. One row per specialty: IEN^NAME.
    DataMapper.define(:order_sheets_all) do |m|
      m.rpc "ORWOR TSALL"
      m.field 0, :ien, :integer
      m.field 1, :name
    end

    # ========================================================================
    # SYMPTOM CATALOG (ORWDAL32*)
    # ========================================================================

    # ORWDAL32 SYMPTOMS — SYMPTOMS^ORWDAL32 as built (OR*3.0*233; the public
    # FOIA tree still carries the pre-233 tag) answers Y(I)=IEN_U_FROM
    # (ORWDAL32.m:118). Since 233 the walk also indexes each synonym as
    # SYN_$C(9)_"<"_NAME_">"_U_NAME (ORWDAL32.m:109-111), so a synonym row is
    #   IEN ^ SYNONYM<tab><NAME> ^ NAME
    # and a plain row is IEN ^ NAME. There is no SNOMED column; piece 3 is the
    # preferred symptom name, present on synonym rows only (#221).
    DataMapper.define(:symptom_search) do |m|
      m.rpc "ORWDAL32 SYMPTOMS"
      m.field 0, :ien, :integer
      m.field 1, :name
      m.field 2, :preferred_name
    end

    # ORWDAL32 ALLERGY MATCH — ALLSRCH^ORWDAL32 as built (IHS/MSC/MGH mods,
    # OR*3.0*233). One header row per source file it searched,
    #   SOURCE ^ FILE NAME ^^^ TOP ^ +
    # then that file's matches,
    #   IEN ^ NAME ^ ROOT ^ ALLERGY TYPE ^ SOURCE
    # ROOT is the cross-reference walked, without its leading caret
    # (GMRD(120.82,"B")). Read by RpmsRpc::Allergen.search (#762).
    DataMapper.define(:allergen_match) do |m|
      m.rpc "ORWDAL32 ALLERGY MATCH"
      m.field 0, :ien
      m.field 1, :name
      m.field 2, :root
      m.field 3, :type
      m.field 4, :source
    end

    # ORWDAL32 DEF — defaults tree for the allergy-symptom entry UI. Takes
    # no params and returns a typed-tree response: lines starting with "~"
    # are category headers, lines starting with "i" are items belonging to
    # the most recent category and encode (type_code, label) via ^.
    # Example:
    #   ~Reactions
    #   iD^Drug
    #   iF^Food
    # The mapping returns the raw lines; api/symptom.rb parses the tree.
    DataMapper.define(:symptom_defaults) do |m|
      m.rpc "ORWDAL32 DEF"
      m.text_blob :tree_text
    end

    # ========================================================================
    # IMAGING (ORWRA IMAGING*, MAG*)
    # ========================================================================

    # ORWRA IMAGING EXAMS1 — EXAMS1^ORWRA. GET^ORWRA writes each exam row as
    # SITE ^ ID ^ (9999999.9999-ID) ^ the EN1^RAO7PC1 row, SITE being
    # "name;station" because EXAMS1 asks for it (ORWRA.m, GET). The exam ID is
    # the inverse exam date, a dash and the case IEN; the RAO7PC1 row starts
    # procedure ^ case number ^ report status ^ abnormal alert flag
    # (RAO7PC1A.m, SETDATA). The reply's first node is BEG^END^MAX, which
    # Image.exams_for_patient drops. Proven live on a filed exam (#766).
    DataMapper.define(:image_exams) do |m|
      m.rpc "ORWRA IMAGING EXAMS1"
      m.field 0, :site                          # $$SITE^VASITE name;station
      m.field 1, :exam_id                       # inverse date-case IEN
      m.field 2, :datetime, :fileman_datetime   # 9999999.9999-ID: the exam date/time
      m.field 3, :procedure                     # RAD/NUC MED PROCEDURE (#71) name
      m.field 4, :case_number                   # EXAMINATIONS (#70.03) .01
      m.field 5, :status                        # report status, "No Report" when none
      m.field 6, :abnormal                      # abnormal alert flag: Y or empty
    end

    # ========================================================================
    # ADT / PATIENT MOVEMENT reads (ORWPT — stock VistA over ^DGPM #405)
    # ========================================================================
    #
    # These are the ADT/movement RPCs that actually exist in the #8994 registry.
    # There is NO stock movement-WRITE RPC (admit/transfer/discharge): the BPRM
    # twin's ADT-write scenario (#15) requires a new FileMan-safe (^DIE/DGPMV*)
    # server RPC to be authored — tracked with openrpms#371. Parameter/response
    # shapes below are from ORWPT.m (Order Entry) entry points ADMITLST/INPLOC/
    # DISCHRG in FOIA-RPMS.

    # ORWPT ADMITLST — ADMITLST^ORWPT. A patient's admission movements (multi-
    # line). Format: MOVE_DATETIME^HOSP_LOC_IEN^WARD_LOC_NAME^MOVEMENT_TYPE^
    #   MOVEMENT_IEN^TIU_DISCHARGE_SUMMARY_DA. Param: DFN.
    DataMapper.define(:patient_admissions) do |m|
      m.rpc "ORWPT ADMITLST"
      m.field 0, :movement_datetime, :fileman_datetime
      m.field 1, :location_ien,      :integer
      m.field 2, :location
      m.field 3, :movement_type
      m.field 4, :movement_ien,      :integer
      m.field 5, :tiu_document_ien,  :integer
    end

    # ORWPT INPLOC — INPLOC^ORWPT. A patient's current inpatient location
    # (single line). Format: HOSP_LOC_IEN^WARD_NAME^WARD_SYNONYM (WARD
    # LOCATION #42 0-node piece 3). Param: DFN.
    # NB a leading 0 alone does not mean "not admitted": REC starts at 0 and
    # only the HOSP_LOC piece stays 0 when the ward has no 44-node link, so
    # an admitted patient on an unlinked ward is "0^MED WARD^MW"
    # (ORWPT.m:222-227); not-admitted is "0^^". RpmsRpc::Adt.current_location
    # makes the distinction.
    DataMapper.define(:patient_current_location) do |m|
      m.rpc "ORWPT INPLOC"
      m.field 0, :location_ien, :integer
      m.field 1, :ward
      m.field 2, :ward_synonym
    end

    # ORWPT DISCHARGE — DISCHRG^ORWPT. Discharge date/time for the admission
    # identified by (DFN, ADMIT_DATETIME). Params: DFN^ADMIT_DATETIME.
    # Scalar kept as :string — the routine returns bare DT (today, date-only)
    # on every miss (ORWPT.m:205,207), so RpmsRpc::Adt.discharge_datetime
    # must see the raw value to treat date-only replies as the no-data
    # sentinel rather than a discharge at midnight today.
    DataMapper.define(:patient_discharge) do |m|
      m.rpc "ORWPT DISCHARGE"
      m.scalar :discharge_datetime, :string
    end

    # ========================================================================
    # GENERIC FILEMAN CRUD (DDR*)
    # ========================================================================
    #
    # Stock-VistA RPCs used by the FileMan Delphi Components wrapper
    # (RpmsRpc::DdrFileman), Patient.contact and RpmsRpc::Tribal. Every wire shape below is cited to the M
    # routine serving the RPC in the bcer-9.0-ydb corpus
    # (openrpms/data/standup/bcer-9.0-ydb/r/); tag^routine bindings are from
    # the live #8994 REMOTE PROCEDURE dump (.broker_dumps_8994_20260607.txt):
    #
    #   DDR LISTER            → LISTC^DDR       (return type 4 = GLOBAL ARRAY)
    #   DDR LOCK/UNLOCK NODE  → LOCKC^DDR1      (return type 1 = SINGLE VALUE)
    #   DDR GETS ENTRY DATA   → GETSC^DDR2      (return type 2)
    #   DDR FILER             → FILEC^DDR3      (return type 2)
    #   DDR VALIDATOR         → VALC^DDR3       (return type 2)
    #   DDR KEY VALIDATOR     → KEYVAL^DDR3 as registered; the code is
    #                           KEYVAL^DDR4 (return type 2)
    #
    # All take LIST params (named or numeric subscripts) — see
    # CiaClient#call_rpc_raw for the {CIA} wire encoding of subscripted
    # params (CIANBLIS.m, DOACTION lines 128-134).

    # DDR LISTER — LIST^DIC projection. One list param with subscripts
    # FILE/IENS/FIELDS/FLAGS/MAX/FROM/PART/XREF/SCREEN/ID/OPTIONS
    # (PARSE^DDR: DDR.m:53-65). Multi-line reply parsed by
    # DdrFileman.lister ("[Misc]"/"MORE^..", then V0 "[Data]" + packed
    # rows + "[Errors]" — DDR.m:21-30 — or V1 "[BEGIN_diDATA]" + packed
    # rows + "[END_diDATA]" and "[BEGIN_diERRORS]" — DDR.m:31-41, the
    # shape XwbClient gets because it sends RPC version "1").
    DataMapper.define(:ddr_lister) do |m|
      m.rpc "DDR LISTER"
      m.text_blob :lines
    end

    # DDR LOCK/UNLOCK NODE — incremental M LOCK on a global node. One list
    # param: NODE, LOCKMODE (truthy = lock, absent = unlock), TIMEOUT
    # (default 5s). Reply DDROK: "1" acquired/released, "0" timed out
    # (LOCKC^DDR1: DDR1.m:18-30).
    DataMapper.define(:ddr_lock_unlock_node) do |m|
      m.rpc "DDR LOCK/UNLOCK NODE"
      m.scalar :ok, :boolean
    end

    # DDR GETS ENTRY DATA — GETS^DIQ projection. One list param with
    # subscripts FILE/IENS/FIELDS/FLAGS[/OPTIONS] (PARSE^DDR2:
    # DDR2.m:113-121). Multi-line reply parsed by DdrFileman.gets_entry
    # (default no-OPTIONS format: "[Data]" +
    # "FILE^IEN^FIELD^INTERNAL^EXTERNAL" rows / "[ERROR]" — GETSC^DDR2:
    # DDR2.m:22-43,61).
    DataMapper.define(:ddr_gets_entry_data) do |m|
      m.rpc "DDR GETS ENTRY DATA"
      m.text_blob :lines
    end

    # DDR FILER — UPDATE^DIE ("ADD" mode) / FILE^DIE (other modes) filer.
    # Params: MODE literal, DDRROOT list of "FILE^FIELD^IENS^VALUE" rows,
    # FLAGS literal, DDRIENS list pinning placeholder IENs
    # (FILEC^DDR3: DDR3.m:7-24; FDASET^DDR3: DDR3.m:26-35). Multi-line
    # reply parsed by DdrFileman.filer ("[Data]" + "+n,^IEN" rows /
    # "[BEGIN_diERRORS]" block — DDR3.m:19-23,63-79).
    DataMapper.define(:ddr_filer) do |m|
      m.rpc "DDR FILER"
      m.text_blob :lines
    end

    # DDR VALIDATOR — VAL^DIE for one field value. One list param with
    # subscripts FILE/IENS/FIELD/VALUE (VALC^DDR3: DDR3.m:37-44).
    # Multi-line reply parsed by DdrFileman.validate_field ("[FILLER]",
    # "[Data]", internal result — "^" when invalid — then the external
    # form: DDR3.m:45-50).
    DataMapper.define(:ddr_validator) do |m|
      m.rpc "DDR VALIDATOR"
      m.text_blob :lines
    end

    # DDR KEY VALIDATOR — $$KEYVAL^DIEVK over an FDA built from one list
    # param of alternating "FILE^IENS^FIELD" / value rows (KEYVAL^DDR4 +
    # FDASET2^DDR4: DDR4.m:4-19). Reply DDROUT(1) = "1" | "0", parsed by
    # DdrFileman.validate_key. #8994 on bcer-9.0 names KEYVAL^DDR3, which
    # does not exist: the live call answers %YDB-E-LABELMISSING.
    DataMapper.define(:ddr_key_validator) do |m|
      m.rpc "DDR KEY VALIDATOR"
      m.text_blob :lines
    end

    # ========================================================================
    # PCE ENCOUNTER READS (ORWPCE*)
    # ========================================================================

    # TIU GET ALERT INFO — the patient of a TIU note, for the ClinicalEvent
    # note guard (#531). GETALRT^TIUSRVR (TIUSRVR.m:67-84) takes one
    # parameter, XQAID: it strips the letters from $P(XQAID,";",1) for
    # TIUDA, so a bare note IEN asks for that note. It answers -1 when
    # ^TIU(8925,TIUDA,0) is missing or its document type or patient (node 0
    # piece 2) is empty, and TIUDA^DFN^ORTAB otherwise. Read-only. On the
    # pinned build only OR CPRS GUI CHART registers it, so the mapping binds
    # that option. (TIU LOAD RECORD FOR EDIT was rejected: GET4EDIT requires
    # EDIT RECORD authority via CANDO and sets ^TIU(8925,"ASAVE",DUZ,TIUDA),
    # a write.) ClinicalEvent reads the reply's first line itself.
    DataMapper.define(:tiu_note_patient) do |m|
      m.rpc "TIU GET ALERT INFO"
      m.context "OR CPRS GUI CHART"
      m.scalar :note_patient, :string
    end

    # ORWPCE GET VISIT — the visit IEN for a note, or for a location lookup.
    # GETVISIT^ORWPCE2 (ORWPCE2.m:64-67): a note IEN below 1 asks
    # $$GETENC^PXAPI(DFN, $P(VSITSTR,";",2), $P(VSITSTR,";")). Any other
    # note reads $P(^TIU(8925,IEN,0),U,3) and ignores DFN. -1 and an empty
    # reply are "no visit", never an IEN.
    DataMapper.define(:pce_get_visit) do |m|
      m.rpc "ORWPCE GET VISIT"
      m.scalar :visit_ien, :string
    end
    DataMapper[:pce_get_visit].define_singleton_method(:parse_scalar) do |response|
      text = normalize_line(response).to_s.strip
      return nil unless text.match?(/\A[1-9]\d*\z/)

      text.to_i
    end

    # ORWPCE HASVISIT — -1 no visit, 0 stand-alone, 1 appointment-linked.
    # HASVISIT^ORWPCE (ORWPCE.m:118-123) starts at -1. A positive note IEN
    # reads the visit from ^TIU(8925,IEN,0) piece 3; otherwise
    # $$GETENC^PXAPI(DFN,ORDTE,ORLOC). A positive visit becomes
    # $$VST2APPT^PXAPI (VST2APPT^PXUTL1, PXUTL1.m:65-78): 1 when an
    # appointment points at the visit, 0 when it does not.
    DataMapper.define(:pce_has_visit) do |m|
      m.rpc "ORWPCE HASVISIT"
      m.scalar :has_visit, :string
    end
    DataMapper[:pce_has_visit].define_singleton_method(:parse_hasvisit_status) do |response|
      case normalize_line(response).to_s.strip
      when "0" then :stand_alone
      when "1" then :appointment
      when "-1", "" then :none
      end
    end
    DataMapper[:pce_has_visit].define_singleton_method(:parse_scalar) do |response|
      case parse_hasvisit_status(response)
      when :stand_alone, :appointment then true
      when :none then false
      end
    end

    # ORWPCE NOTEVSTR — LOC;FileMan datetime;service category.
    # NOTEVSTR^ORWPCE (ORWPCE.m:112-116): $$VSTRBLD^TIUSRVP(VISIT) when the
    # note's visit pointer (node 12, piece 7) is set; otherwise node 12
    # piece 11, node 0 piece 7, and node 0 piece 13. The header comment on
    # the tag says VSTR^AUTHOR; the tag itself writes the visit string.
    # Nil unless piece 1 is a positive integer and piece 2 is a FileMan
    # datetime. A blank service category is nil.
    DataMapper.define(:pce_note_visit_string) do |m|
      m.rpc "ORWPCE NOTEVSTR"
      m.scalar :visit_string, :string
    end
    DataMapper[:pce_note_visit_string].define_singleton_method(:parse_visit_string) do |response|
      text = normalize_line(response).to_s.strip
      return nil if text.empty? || text == "-1"

      location, datetime, category = text.split(";", 3)
      return nil unless location.to_s.match?(/\A\d+\z/) && location.to_i.positive?
      return nil if FilemanDateParser.parse_datetime_or_date(datetime).nil?

      {
        location_ien: location.to_i,
        datetime_raw: datetime,
        service_category: category.to_s.empty? ? nil : category
      }
    end
    DataMapper[:pce_note_visit_string].define_singleton_method(:parse_scalar) do |response|
      parse_visit_string(response)
    end

    # ORWPCE PCE4NOTE — one encounter, several record types.
    # PCE4NOTE^ORWPCE3 (ORWPCE3.m:4-194). The header is
    # HDR^AllowEdit^CPTRequired^VStr^Author^hasCPT (:5, :20-22). Each later
    # line is a record type (VST, PRV, POV, CPT, IMM, PED, XAM, COM, and the
    # types this bundle does not model). POV, CPT, IMM, PED, and XAM carry a
    # comment index at piece 10, 1-indexed ($P(LST(ILST),U,10)=ICOM);
    # COM^index^text lines are :comments under that integer. CPT modifiers
    # stay at piece 9, 1-indexed. A type with no modeled key is kept on
    # :opaque_records. -1 and an empty reply are not a bundle.
    # text_blob: the lines do not share one caret layout, so the gate does
    # not read them as fields. Row parsing is parse_note_bundle.
    DataMapper.define(:pce_for_note) do |m|
      m.rpc "ORWPCE PCE4NOTE"
      m.text_blob :lines
    end
    DataMapper[:pce_for_note].define_singleton_method(:parse_note_bundle) do |lines|
      rows = Array(lines).map(&:to_s).reject { |line| line.strip.empty? || line.strip == "-1" }
      return nil if rows.empty?

      bundle = {
        header: nil,
        visit: {},
        providers: [],
        diagnoses: [],
        procedures: [],
        immunizations: [],
        patient_education: [],
        exams: [],
        comments: {},
        opaque_records: []
      }
      rows.each { |line| pce_append(bundle, line) }
      bundle
    end
    DataMapper[:pce_for_note].define_singleton_method(:pce_append) do |bundle, line|
      pieces = line.split("^", -1)
      case pieces[0]
      when "HDR" then bundle[:header] = pce_header(pieces)
      when "VST" then pce_visit(bundle, pieces, line)
      when "PRV" then bundle[:providers] << pce_provider(pieces)
      when "POV" then bundle[:diagnoses] << pce_diagnosis(pieces)
      when "CPT" then bundle[:procedures] << pce_procedure(pieces)
      when "IMM" then bundle[:immunizations] << pce_immunization(pieces)
      when "PED" then bundle[:patient_education] << pce_education(pieces)
      when "XAM" then bundle[:exams] << pce_exam(pieces)
      when "COM" then pce_comment(bundle, pieces, line)
      else bundle[:opaque_records] << { record_type: pieces[0], raw: line }
      end
    end
    DataMapper[:pce_for_note].define_singleton_method(:pce_text) do |value|
      text = value.to_s
      text.empty? ? nil : text
    end
    DataMapper[:pce_for_note].define_singleton_method(:pce_positive_integer) do |value|
      text = value.to_s
      text.match?(/\A[1-9]\d*\z/) ? text.to_i : nil
    end
    # Piece 5 (1-indexed) is the note author, $P(^TIU(8925,IEN,12),U,2)
    # (ORWPCE3.m:22). Exposed as :author_ien, an Integer.
    DataMapper[:pce_for_note].define_singleton_method(:pce_header) do |pieces|
      {
        allow_edit: pce_text(pieces[1]),
        cpt_required: pce_text(pieces[2]),
        visit_string: pce_text(pieces[3]),
        author_ien: pce_positive_integer(pieces[4]),
        has_cpt: pce_text(pieces[5])
      }
    end
    DataMapper[:pce_for_note].define_singleton_method(:pce_visit) do |bundle, pieces, line|
      visit = bundle[:visit]
      code = pieces[1]
      if code == "HL"
        visit[:hospital_location_ien] = pce_text(pieces[2])
        visit[:hospital_location_name] = pce_text(pieces[4])
        return
      end

      key = {
        "DT" => :datetime_raw,
        "PT" => :patient_dfn,
        "PS" => :patient_status,
        "SC" => :service_connected,
        "AO" => :agent_orange,
        "IR" => :ionizing_radiation,
        "EC" => :environmental_contaminants,
        "MST" => :military_sexual_trauma,
        "HNC" => :head_and_neck_cancer,
        "CV" => :combat_veteran
      }[code]
      if key
        visit[key] = pce_text(pieces[2])
      else
        bundle[:opaque_records] << { record_type: "VST", raw: line }
      end
    end
    DataMapper[:pce_for_note].define_singleton_method(:pce_provider) do |pieces|
      { ien: pce_text(pieces[1]), name: pce_text(pieces[4]), primary: pce_text(pieces[5]) }
    end
    DataMapper[:pce_for_note].define_singleton_method(:pce_diagnosis) do |pieces|
      {
        icd_code: pce_text(pieces[1]),
        category: pce_text(pieces[2]),
        narrative: pce_text(pieces[3]),
        primary: pce_text(pieces[4]),
        provider_ien: pce_text(pieces[5]),
        comment_index: pce_positive_integer(pieces[9])
      }
    end
    DataMapper[:pce_for_note].define_singleton_method(:pce_procedure) do |pieces|
      {
        code: pce_text(pieces[1]),
        category: pce_text(pieces[2]),
        narrative: pce_text(pieces[3]),
        quantity: pce_text(pieces[4]),
        provider_ien: pce_text(pieces[5]),
        modifiers: pce_text(pieces[8]),
        comment_index: pce_positive_integer(pieces[9])
      }
    end
    DataMapper[:pce_for_note].define_singleton_method(:pce_immunization) do |pieces|
      {
        ien: pce_text(pieces[1]),
        name: pce_text(pieces[3]),
        series: pce_text(pieces[4]),
        provider_ien: pce_text(pieces[5]),
        comment_index: pce_positive_integer(pieces[9])
      }
    end
    # COM^index^text. The index is piece 10, 1-indexed, on the POV, CPT,
    # IMM, PED, and XAM rows ($P(LST(ILST),U,10)=ICOM), the same integer
    # those rows expose as :comment_index.
    DataMapper[:pce_for_note].define_singleton_method(:pce_comment) do |bundle, pieces, line|
      index = pce_positive_integer(pieces[1])
      if index
        bundle[:comments][index] = pce_text(pieces[2..].join("^"))
      else
        bundle[:opaque_records] << { record_type: "COM", raw: line }
      end
    end
    DataMapper[:pce_for_note].define_singleton_method(:pce_education) do |pieces|
      {
        topic_ien: pce_text(pieces[1]),
        name: pce_text(pieces[3]),
        understanding: pce_text(pieces[4]),
        provider_ien: pce_text(pieces[5]),
        comment_index: pce_positive_integer(pieces[9])
      }
    end
    DataMapper[:pce_for_note].define_singleton_method(:pce_exam) do |pieces|
      {
        exam_ien: pce_text(pieces[1]),
        name: pce_text(pieces[3]),
        result: pce_text(pieces[4]),
        provider_ien: pce_text(pieces[5]),
        comment_index: pce_positive_integer(pieces[9])
      }
    end

    # ORWPCE GET IMMUNIZATION TYPE — IEN^NAME of active immunizations.
    # IMMTYPE^ORWPCE2 (ORWPCE2.m:17-22), ^AUTTIMM. Optional ORDT; the
    # active test on the pinned image is piece 7 of the 0-node = 0.
    DataMapper.define(:pce_immunization_types) do |m|
      m.rpc "ORWPCE GET IMMUNIZATION TYPE"
      m.field 0, :ien, :integer
      m.field 1, :name
    end

    # ORWPCE GET SKIN TEST TYPE — IEN^NAME.
    # SKTYPE^ORWPCE2 (ORWPCE2.m:25-30), ^AUTTSK, inactive when piece 3 is set.
    DataMapper.define(:pce_skin_test_types) do |m|
      m.rpc "ORWPCE GET SKIN TEST TYPE"
      m.field 0, :ien, :integer
      m.field 1, :name
    end

    # ORWPCE GET EXAM TYPE — IEN^NAME.
    # EXAMTYPE^ORWPCE2 (ORWPCE2.m:51-53), ^AUTTEXAM, inactive when piece 4 is set.
    DataMapper.define(:pce_exam_types) do |m|
      m.rpc "ORWPCE GET EXAM TYPE"
      m.field 0, :ien, :integer
      m.field 1, :name
    end

    # ORWPCE GET EDUCATION TOPICS — IEN^NAME.
    # EDTTYPE^ORWPCE2 (ORWPCE2.m:33-35), ^AUTTEDT, inactive when piece 3 is set.
    DataMapper.define(:pce_education_topics) do |m|
      m.rpc "ORWPCE GET EDUCATION TOPICS"
      m.field 0, :ien, :integer
      m.field 1, :name
    end

    # ORWPCE GET HEALTH FACTORS TY — IEN^NAME, plus category pieces.
    # HFTYPE^ORWPCE2 (ORWPCE2.m:38-48): IEN^name, and when ADDCATS is true
    # also $P(0-node,U,10)^$P(0-node,U,3) (category, category IEN). Blank
    # lines are not rows. Without ADDCATS the category pieces are absent.
    DataMapper.define(:pce_health_factor_types) do |m|
      m.rpc "ORWPCE GET HEALTH FACTORS TY"
      m.field 0, :ien, :integer
      m.field 1, :name
      m.field 2, :category
      m.field 3, :category_ien, :integer
    end
    # The ADT patient-selection RPCs a VueCentric session sends (DGWPT,
    # DGWPT1, DPTLK6; RpmsRpc::DgPatientSelect). The build lists them in CIAV
    # VUECENTRIC only, so each binds it (ADR 0011). Each answers a single
    # value or a short list, read as lines.
    {
      dgwpt_died_on: "DGWPT DIEDON",                    # DIEDON^DGWPT: +^DPT(DFN,.35)
      dgwpt_sensitive_check: "DGWPT SELCHK",            # SELCHK^DGWPT: $$EN1^DGQPT2
      dgwpt_select: "DGWPT SELECT",                     # SELECT^DGWPT: the banner pieces; sets ^DISV
      dgwpt_last_selected: "DGWPT TOP",                 # TOP^DGWPT: ^DISV(DUZ,"^DPT(")
      dgwpt_clinic_ranges: "DGWPT CLINRNG",             # CLINRNG^DGWPT: six fixed ranges
      dgwpt_primary_care: "DGWPT1 PRCARE",              # PRCARE^DGWPT1: team^provider^attending
      dg_means_test_required: "DG CHK PAT MEANS TEST REQUIRED" # GUIMT^DPTLK6
    }.each do |name, rpc|
      DataMapper.define(name) do |m|
        m.rpc rpc
        m.context "CIAV VUECENTRIC"
      end
    end
  end
end
