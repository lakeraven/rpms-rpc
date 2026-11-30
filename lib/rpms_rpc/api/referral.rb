# frozen_string_literal: true

require_relative "../mappings"
require_relative "../context_scope"
require_relative "../rcis_wire"
require_relative "../shape"
require_relative "ddr_fileman"

module RpmsRpc
  # Symbolic API for referral records. Read via referral_search /
  # referral_detail; write via the BMC RCIS RPCs (see {add}).
  #
  # ## Context — this module binds it, callers do not (rpms-rpc#258)
  #
  # RPC registration is OPTION-scoped (RpmsRpc::ContextScope): the broker
  # answers "may this session run this RPC?" from the RPC multiple of the
  # option bound right now. On a built 9.0 image the BMC* RPCs are listed in
  # the RPC multiple of ONE file-19 option, BMCRPC ("the broker context for
  # RCIS component in the EHR GUI"; 22 entries: the 21 BMC names below plus
  # ORWDXIHS CLININD), and in no other — not the option a CIA sign-on binds
  # (CIAV VUECENTRIC) and not OR CPRS GUI CHART. A user without XUPROGMODE
  # calling them under the sign-on option is simply denied.
  #
  # So every method that reaches the wire scopes itself to BMCRPC via
  # ContextScope.scoped (bind, run, restore the caller's option), the way
  # RpmsRpc::Agg does for AGGRPC. A client that cannot scope contexts runs
  # as-is. A programmer-key session bypasses the check either way, so only a
  # non-programmer run is evidence of this bind.
  #
  # One call is not a BMC RPC: find reads the entry with DDR GETS ENTRY
  # DATA, which BMCRPC does not list, under the caller's option (#767).
  #
  # The BMC methods call their RPC unconditionally. A broker that does not
  # serve it raises Client::RpcNotAvailableError; one that serves it but not
  # to this user raises Client::RpcRefusedError (#363).
  module Referral
    extend self
    extend Shape::Declarable

    # The context option the BMC* RPCs are registered under — see the module
    # doc. Every method here binds it.
    CONTEXT = "BMCRPC"

    # STATUS OF REFERRAL (file 90001, field .15) code for a cancelled
    # referral: X, CLOSED-NOT COMPLETED. RCIS's own reports skip X as
    # "cancelled" (BMCRR121.m:39, BMCRR41.m:38).
    CANCELLED_STATUS = "X"

    # STATUS OF REFERRAL (.15) set of codes on the pinned build:
    # A:ACTIVE;A1:APPROVED;C1:CLOSED-COMPLETED;X:CLOSED-NOT COMPLETED.
    STATUS_CODES = %w[A A1 C1 X].freeze

    # Every referral on file for one patient: BMC SEARCH REFERRAL, which is
    # SRCHREF^BMCRPC1(RSLT,PATIENT,REFPRVDR,STRTDATE,ENDDATE,RECNMBR,STATUS)
    # (BMCRPC1.m:9). All six formals are sent, because the routine reads
    # RECNMBR and REFPRVDR without $G (BMCRPC1.m:32,34) and a formal the
    # broker is not sent is undefined: a DFN-only frame died with LVUNDEF
    # RECNMBR at SRCHREF+23 (#210). The five after the patient mean "no filter":
    #   REFPRVDR ""  no referring-provider screen (BMCRPC1.m:34)
    #   STRTDATE ""  no start date (BMCRPC1.m:40)
    #   ENDDATE  ""  no end date (BMCRPC1.m:41)
    #   RECNMBR  ""  +"" is not > 0, so "*": every record (BMCRPC1.m:32)
    #   STATUS   ""  no status screen (BMCRPC1.m:25,35)
    SEARCH_NO_FILTERS = [ "", "", "", "", "" ].freeze

    def for_patient(dfn)
      in_context { DataMapper.referral_search.fetch_many(dfn.to_s, *SEARCH_NO_FILTERS) }
    end
    shape :for_patient, resource: "referrals", verb: "GET", path: "/patients/{dfn}/referrals"

    # The status screen SRCHREF^BMCRPC1 builds for "Active/Approved": STATUS
    # OF REFERRAL (.15) A (ACTIVE) or A1 (APPROVED), the two codes of a
    # referral not yet closed either way (BMCRPC1.m:40-41).
    PENDING_STATUS = "Active/Approved"

    # The most entries one cross-patient BMC SEARCH REFERRAL returns: with no
    # patient and no provider, the routine lists at most 100 (BMCRPC1.m:47).
    SEARCH_PAGE = 100

    # The referrals still open, ACTIVE or APPROVED, for every patient, whose
    # DATE INITIATED (.01) is in from..to (Dates, both ends included).
    #
    # BMC SEARCH REFERRAL with no PATIENT and no REFPRVDR takes its third
    # path: LIST^DIC on the B index of .01 from the start date, screened to
    # .01 >= from, .01 <= to and the PENDING_STATUS codes, at most
    # SEARCH_PAGE entries (BMCRPC1.m:42-47). A full page is followed by
    # another from the last date it reached, and entries already read are
    # kept once, so the answer is every match, oldest first. A single date
    # with more than SEARCH_PAGE pending referrals cannot be paged past, and
    # raises Client::RpcError rather than answer short.
    #
    # Rows are referral_search's: :ien (the #90001 IEN), :date, :patient_dfn,
    # :patient_name, :status ("ACTIVE" or "APPROVED"), :referral_number, and
    # the rest of that mapping.
    def pending(from:, to:)
      raise ArgumentError, "from and to must be Dates" unless from.is_a?(Date) && to.is_a?(Date)
      raise ArgumentError, "from (#{from}) is after to (#{to})" if from > to

      in_context do
        rows = {}
        start = from
        loop do
          page = DataMapper.referral_search.fetch_many("", "", external_date(start), external_date(to), "", PENDING_STATUS)
          fresh = page.reject { |row| rows.key?(row[:ien]) }
          fresh.each { |row| rows[row[:ien]] = row }
          break if page.size < SEARCH_PAGE

          last = page.filter_map { |row| row[:date] }.max
          if fresh.empty? || last.nil?
            raise Client::RpcError, "BMC SEARCH REFERRAL: more than #{SEARCH_PAGE} pending referrals initiated on " \
                                    "#{external_date(start)}; one call returns at most #{SEARCH_PAGE}, so they cannot all be read"
          end

          start = last
        end
        rows.values
      end
    end
    shape :pending, resource: "referrals", verb: "GET", path: "/referrals/pending"

    # RCIS REFERRAL, the file BMC GET REFERRAL reads.
    REFERRAL_FILE = "90001"

    # One of the patient's referrals by RCIS REFERRAL (#90001) IEN, with its
    # diagnoses and notes named from the sections GTRFBYID^BMCRPC1 appends
    # (#210).
    #
    # BMC GET REFERRAL reads the referral by its IEN alone, so find binds
    # the read to the patient, as Medication.find does (rpms-rpc#837,
    # rpms-rpc#919): it lists the patient's referrals first (for_patient,
    # BMC SEARCH REFERRAL with no filters) and reads only an IEN on that
    # list. nil for an IEN the list does not give, with only the list sent;
    # nil, with nothing sent, for a DFN or an IEN that is not a positive
    # integer.
    #
    # Nil for a referral not on file, and for one with no REFERRAL # (.02).
    # The routine cannot answer either: for an IEN not on file it answers
    # "Not a valid Referral Ien" as a scalar under a GLOBAL ARRAY RPC
    # (BMCRPC1.m:57), which the broker reads as a global name and raises an
    # M error on; and it finds the record by .02 on the C index
    # (BMCRPC1.m:62-65), so a referral without a number dies with GVUNDEF
    # ^TMP($J,"PRNRC",1) (#767). RCIS always files a number, so the second is
    # a data problem, not a referral a user made. A referral not on file is
    # on no patient's list; for one on the list, find checks .01 and .02
    # with DDR GETS ENTRY DATA under the caller's context, and does not call
    # BMC GET REFERRAL when the entry has no number. When that check gets no
    # reply at all, find reads as it did before it.
    def find(dfn, ien)
      return nil unless positive_id?(dfn) && positive_id?(ien)
      return nil unless patients?(dfn, ien)
      return nil if numbered?(ien) == false

      record = in_context { DataMapper.referral_detail.fetch_one(ien.to_s) }
      record && name_sections(record)
    end

    # SETREFRL^BMCRPC2's formals after RSLT, RFDT through RDDX (BMCRPC2.m:8).
    ADD_PARAMETERS = 40

    # File a new referral through BMC ADD REFERRAL (SETREFRL^BMCRPC2) with
    # all ADD_PARAMETERS of its parameters, in its order, "" for one not
    # given. Any other count is refused before anything is sent (#877): on
    # YottaDB the broker packs a frame into the routine's one array formal
    # only past 31 parameters, so a shorter one dies "More actual parameters
    # than formal parameters" (as captured), and the broker takes at most 40.
    def add(*params)
      unless params.size == ADD_PARAMETERS
        raise ArgumentError, "BMC ADD REFERRAL takes all #{ADD_PARAMETERS} of SETREFRL^BMCRPC2's parameters " \
                             "(\"\" for one not given); got #{params.size}"
      end

      bmc_scalar_result(:bmc_add_referral, *params)
    end
    shape :add, resource: "referrals", verb: "POST", path: "/referrals"

    # UPDREFRL^BMCRPC2's formals after RSLT, REFIEN through DUPREF
    # (BMCRPC2.m:168-174; on IRIS they are the routine's own 35 formals).
    UPDATE_PARAMETERS = 35

    # The fields update takes, by the 1-based position of their formal in
    # UPDREFRL. Each name is the one find reads the same field back as,
    # where it reads it.
    UPDATE_FIELDS = {
      type: 2,                          # TYPE, .04: C, I, O or N
      visit_type: 3,                    # INOROUT, .14: I or O
      icd_category_ien: 4,              # ICDCAT, .12
      cpt_category_ien: 5,              # CPTCAT, .13
      purpose: 6,                       # PURPOSE, 1201
      priority_ien: 7,                  # PRIORITY, .32 (RCIS MEDICAL PRIORITIES)
      referred_to_ien: 8,               # TYPEEXT: .07, .08 or .23 by type
      visit_number: 9,                  # VISITS, 1111
      scheduling_notes: 10,             # NOTESCHD, 1301
      medical_history: 11,              # HXCMNTS, "~" between lines
      include_consultation_report: 13,  # ICSRP, 411
      include_face_sheet: 14,           # IFSHT, 405
      include_health_summary: 15,       # IHLSM, 406
      include_history_and_physical: 16, # IHSPH, 408
      include_ekg: 17,                  # IEKG, 407
      include_lab_report: 18,           # ILBRP, 412
      include_pcc_visit_form: 19,       # IPCC, 401
      include_prenatal_record: 20,      # IPRNL, 403
      include_tubal_consent: 21,        # ITUBL, 404
      include_clinic_notes: 22,         # ICLNT, 402
      include_xray_report: 23,          # IXRYR, 409
      include_xray_film: 24,            # IXRYF, 410
      business_office_notes: 25,        # BCMNTS
      other_type_ien: 26,               # OTHRTYP, .09
      snomed_ct: 27,                    # SNMDCT, to the V REFERRAL
      problem_ien: 28,                  # PROB, to the V REFERRAL
      snomed_code: 29,                  # SNMDST, the 2200 multiple
      case_notes: 30,                   # CN
      diagnosis_code: 31,               # RDCODE, an ICD DIAGNOSIS (#80) code
      diagnosis_narrative: 32,          # RDN, its provider narrative
      provider_ien: 34                  # RQPR, .06
    }.freeze

    # The SCHED WI DAY formal (12): "DAYS^MM/DD/YYYY@HH:MM", the second piece
    # the expected begin date of service (1106).
    SCHEDULE_PARAMETER = 12

    # The twelve INCLUDE flags, Y or N.
    INCLUDE_FIELDS = UPDATE_FIELDS.keys.select { |name| name.start_with?("include_") }.freeze

    # Save a referral through BMC UPDATE REFERRAL (UPDREFRL^BMCRPC2), the
    # whole-form save of the RCIS referral screen. It sends all
    # UPDATE_PARAMETERS of the routine's parameters, "" for a field not
    # given (#877).
    #
    # A field not given is left as it is, except for these, which the
    # routine files whatever it is sent:
    # - each INCLUDE flag (include_*): true files Y, false files N, and one
    #   not given is cleared ("YN"[""] is true in M);
    # - the expected begin date (1106): filed from expected_begin, a Time,
    #   and deleted when it is not given;
    # - ADDITIONAL INFO (.34), set from the flags, and DATE LAST UPDATED (.27).
    #
    # A CLOSED referral (C1 or X) takes only its notes (medical_history,
    # business_office_notes, case_notes).
    #
    # diagnosis_code and diagnosis_narrative go together: given both,
    # UPDREFRL calls EDITRD^BMCRPC5 (BMCRPC2.m:260; BMCRPC5.m:111-128), which
    # deletes the referral's RCIS DIAGNOSIS (#90001.01) entries and files
    # this one, as provisional and primary, its narrative added to PROVIDER
    # NARRATIVE (#9999999.27) when new. The code must be an ICD DIAGNOSIS
    # (#80) code ("E11.9"). For one not on file EDITRD deletes the
    # referral's diagnoses, files nothing, and UPDREFRL still answers "~`1",
    # so the code is looked up first (DDR LISTER on #80's B index, in the
    # caller's option) and one not on file is refused with nothing sent:
    # { success: false, message: }. The list of other diagnoses to keep
    # (33, DXS) is sent empty,
    # so the given one is the referral's only diagnosis afterwards. One
    # without the other raises ArgumentError: the routine would skip both.
    # Reading it back needs openrpms#1271's fix, first released in
    # bcer-9.0-20261124-60d39b6-ydb (rpms-rpc#915). DUPREF (35) is sent
    # empty: UPDREFRL does not read it.
    #
    # Returns { success:, message:, raw: }: "~`1" when filed, "~`0^message"
    # when refused. An unknown field, or a flag that is not true or false,
    # raises ArgumentError before anything is sent.
    def update(ien, expected_begin: nil, schedule_within_days: nil, **fields)
      unknown = fields.keys - UPDATE_FIELDS.keys
      raise ArgumentError, "Referral.update: unknown field(s) #{unknown.join(', ')}" unless unknown.empty?
      if fields.key?(:diagnosis_code) ^ fields.key?(:diagnosis_narrative)
        raise ArgumentError, "Referral.update: diagnosis_code and diagnosis_narrative go together"
      end
      if fields.key?(:diagnosis_code) && !icd_code_on_file?(fields[:diagnosis_code])
        return { success: false, message: "ICD DIAGNOSIS #{fields[:diagnosis_code]} is not on file; nothing was sent", raw: nil }
      end

      params = [ ien.to_s ] + ([ "" ] * (UPDATE_PARAMETERS - 1))
      fields.each { |name, value| params[UPDATE_FIELDS.fetch(name) - 1] = update_value(name, value) }
      params[SCHEDULE_PARAMETER - 1] = schedule(schedule_within_days, expected_begin)
      bmc_scalar_result(:bmc_update_referral, *params)
    end
    shape :update, resource: "referrals", verb: "PUT", path: "/referrals/{ien}"

    # The STANDARD IHS REFERRAL LETTER for one of the patient's referrals, as
    # text (PRINT^BMCRPC5, BMCRPC5.m:50-64).
    #
    #   print(dfn, ien) => "..."
    #
    # BMC PRINT REFERRAL takes the referral alone, so print takes the patient
    # too and prints only a referral on the patient's list (for_patient, BMC
    # SEARCH REFERRAL with no filters, as find does; rpms-rpc#919): nil for a
    # referral the list does not give, with only the list sent; nil, with
    # nothing sent, for a DFN or an IEN that is not a positive integer.
    def print(dfn, ien, *params)
      return nil unless positive_id?(dfn) && positive_id?(ien)
      return nil unless patients?(dfn, ien)

      bmc_text(:bmc_print_referral, ien.to_s, *params)
    end
    shape :print, resource: "referrals", verb: "POST", path: "/patients/{dfn}/referrals/{ien}/print"

    def update_status(ien, status, *params)
      bmc_scalar_result(:bmc_referral_status_update, ien.to_s, status.to_s, *params)
    end
    shape :update_status, resource: "referrals", verb: "PUT", path: "/referrals/{ien}/status"

    # Cancel a referral: file its status as CANCELLED_STATUS through BMC
    # REFERRAL STATUS UPDATE (UPDTSTRF^BMCRPC3(RSLT,REFIEN,STATUS),
    # BMCRPC3.m:179-190), under CONTEXT. RCIS has no delete; this replaces
    # the removed `delete`. The routine files field .15 and nothing else, so
    # there is no reason argument: a cancellation reason is not filed by it.
    #
    # Returns { success:, message:, raw: }. The routine answers "1" when it
    # filed and "~`0^message" when it refused. On builds without
    # openrpms#702 its refusal path QUITs with a value under a broker that
    # DOes the tag, and the call raises Client::RpcError instead.
    def cancel(ien)
      return failure if invalid_id?(ien)

      in_context do
        result = bmc_scalar_result(:bmc_referral_status_update, ien.to_s.strip, CANCELLED_STATUS)
        refusal = result[:raw].to_s.match(/\A~`0\^?(.*)\z/m)
        refusal ? result.merge(success: false, message: refusal[1].strip) : result
      end
    end
    shape :cancel, resource: "referrals", verb: "POST", path: "/referrals/{ien}/cancel"

    # File a checked STATUS OF REFERRAL (.15) through BMC REFERRAL STATUS
    # UPDATE, UPDTSTRF^BMCRPC3(RSLT,REFIEN,STATUS) (BMCRPC3.m:179-190), under
    # CONTEXT, and decide success by reading .15 back (rpms-rpc#722). Observed
    # live on the pinned build:
    # 1. FILE^DIE is called without the E flag, so the routine files any
    #   string ("H" was filed): status must be one of STATUS_CODES, checked here.
    # 2. The routine NEWs neither FDA nor ERR1, and FILE^DIE kills the FDA only
    #   when it files without error (DIEF.m:24). After one failed update in a
    #   broker session the failed write stays queued: every later update in
    #   that session re-files every queued entry (on any referral) and answers
    #   the stale "~`0^...". So a "~`0" reply is :session_poisoned whatever .15
    #   reads back, and the session must be closed; a "1" reply is decided by
    #   the read-back.
    # 3. In an option without the RPC the broker refuses it, and
    #   Client::RpcRefusedError propagates.
    #
    # Filing .15 fires its cross-references (^DD(90001,.15,1) on the pinned
    # build): the triggers on .16, .17 (today), .24 (DUZ) and 1305, an
    # approval alert on A1 (APRV^BMCALERT, BMCALERT.m:91), and on C1 the CPT
    # consistency check BMCPXCHK, which sends a bulletin (EN3^BMCBULL) when
    # the CPT category and procedures disagree.
    #
    # The entry is locked (with_referral_lock: DDR LOCK/UNLOCK NODE on
    # ^BMCREF(ien), timeout 5, in the caller's option) from before the first
    # read until after the read-back. UPDTSTRF takes no lock itself; the lock
    # excludes FileMan's interactive editors and other gem callers, which
    # lock the entry.
    #
    # .15 is read before and after with DDR GETS ENTRY DATA in the caller's
    # option; a reply without the .15 row is not read (complete_entry).
    # Returns { success: true, status:, previous_status:, raw: };
    # { success: false, error: :session_poisoned, status: <read back or nil>,
    # previous_status:, message:, raw: } for a "~`0" reply; { success: false,
    # error: :unverified, status: nil, ... } when .15 cannot be read back
    # (it may have filed: read it before resending); { success: false,
    # error: :not_filed, ... } when .15 reads back other than sent; or a
    # refusal (:invalid_ien, :invalid_status, :locked, :unread, :not_found)
    # before anything is written.
    def record_status(ien, status)
      id = referral_ien(ien)
      return refusal(:invalid_ien, "not a referral IEN: #{ien.inspect}") unless id
      unless status.is_a?(String) && STATUS_CODES.include?(status)
        return refusal(:invalid_status, "not a STATUS OF REFERRAL code (#{STATUS_CODES.join(', ')}): #{status.inspect}")
      end

      with_referral_lock(id) { file_status(id, status) }
    end
    shape :record_status, resource: "referrals", verb: "POST", path: "/referrals/status"

    # STATUS OF REFERRAL (.15) codes of a closed referral. UPDREFRL^BMCRPC2
    # files only notes on one of these and silently drops every other field
    # (BMCRPC2.m:168-178).
    CLOSED_STATUSES = %w[C1 X].freeze

    # INCLUDE ... flags, fields 401-412, in UPDREFRL's formal order ICSRP
    # through IXRYF (BMCRPC2.m:161; filed at :218-229). Each one is filed
    # whenever "YN" contains it, and "YN" contains "", so a flag not resent
    # with its current value is deleted: they are read first and resent.
    INCLUDE_FLAG_FIELDS = %w[411 405 406 408 407 412 401 403 404 402 409 410].freeze

    # The range DD 1106's input transform accepts, 2950101 up to 4000101
    # (exclusive); UPDREFRL files without it (no E flag), so it is checked here.
    APPOINTMENT_RANGE = (Date.new(1995, 1, 1)...Date.new(2100, 1, 1)).freeze

    # What record_follow_up compares before and after the write, by name.
    FOLLOW_UP_FIELDS = { appointment: "1106", schedule_within_days: "1302", include_flags: "INCLUDE flags 401-412",
                         snomed_terms: "the SNOMED CT term", case_notes: "the CASE notes" }.freeze

    # A confirmed follow-up on an open referral: the scheduled date of service
    # (1106, ACTUAL APPT/BEGIN DOS) and a case note, filed through BMC UPDATE
    # REFERRAL (UPDREFRL^BMCRPC2, BMCRPC2.m:161-257) under CONTEXT, and
    # decided by reading the referral back. Part of rpms-rpc#722.
    #
    # The routine rewrites the record rather than patching it, so this:
    # - locks the entry (with_referral_lock: DDR LOCK/UNLOCK NODE on
    #   ^BMCREF(ien), timeout 5, in the caller's option) from before the
    #   first read until after the read-back. UPDREFRL takes no lock itself;
    #   the lock excludes FileMan's interactive editors and other gem
    #   callers, which lock the entry, so an edit cannot land between the
    #   read and the rewrite and be reverted;
    # - reads the current state first with DDR GETS ENTRY DATA and DDR LISTER
    #   (stock FileMan, in the caller's option, not BMCRPC): .15, 1106, 1302,
    #   1303, the INCLUDE flags 401-412, the SNOMED CT multiple (#90001.22) and
    #   the CASE notes; a reply without a requested field's row is not read
    #   (complete_entry);
    # - sends all UPDATE_PARAMETERS (35), as update does, so the YottaDB
    #   build's broker packs them as UPDREFRL's P array (openrpms
    #   reconciliation rpms-ops#866: more than 31 parameters go as P(1)..P(n);
    #   a 30-parameter call reaches UPDREFRL(RSLT,P) with too many actuals,
    #   %YDB-E-ACTLSTTOOLONG). RDCODE, RDN, RDT, RQPR and DUPREF go empty:
    #   the diagnosis is filed only when RDCODE and RDN are set, and RQPR and
    #   DUPREF are not read (BMCRPC2.m:174,260);
    # - sends TYPE, INOROUT, ICDCAT, CPTCAT, PURPOSE, PRIORITY, TYPEEXT,
    #   VISITS and NOTESCHD empty, which the routine skips (:192-214);
    # - always sends SCHWIDAY: the routine deletes 1106 when SCHWIDAY carries
    #   no date (:185-191,216-217), so a note-only call resends the date on
    #   file as "<1302>^MM/DD/YYYY@<its time digits exactly>";
    # - resends the INCLUDE flags as read, and the one SNOMED CT term, since
    #   the routine kills ^BMCREF(REFIEN,22) and refiles only SNMDST (:235-236).
    # Every call also sets DATE LAST UPDATED (.27) to today and ADDITIONAL
    # INFO (.34) from the flags, and sends a MailMan notice through
    # SENDXM^BMCRPC3 (:230-232,250); filing 1106 also fires its trigger on
    # 1110 (INP ACTUAL LOS) for an inpatient referral.
    #
    # It refuses, before anything is written: a non-IEN (:invalid_ien), an
    # entry it cannot lock (:locked, nothing else sent), a referral not on
    # file (:not_found) or one it cannot read (:unread, also when the CASE
    # notes cannot be listed), a closed one (:closed, where the
    # routine would file the note and drop the date), one with more than one
    # SNOMED CT term (:several_snomed_terms; all but one would be lost), one
    # linked to an EHR referral (:linked_ehr_referral; field 1303, which the
    # routine also rewrites through UPENVREF^BMCRPC5 with fields this does not
    # read), one whose ADDITIONAL INFO (.34) disagrees with its INCLUDE flags
    # (:additional_info_would_change; the routine recomputes .34 from the
    # flags it is sent), and a note-only call on a 1106 with no time
    # (:date_only_appointment; the routine would file "3261204." with a
    # trailing dot).
    #
    # appointment_on is a Date in APPOINTMENT_RANGE (:invalid_date otherwise,
    # before anything is read) and needs time: "HH:MM", 00:01 to 23:59, with
    # no default; time without appointment_on raises ArgumentError. FILE^DIE runs without the E flag and the routine files
    # "date.digits" as built, so the time goes out as FileMan's canonical
    # digits: no colon, trailing zeros dropped ("09:30" -> "093", "12:00" ->
    # "12"); 00:00 has none and raises ArgumentError. case_note is one line of
    # text, filed as a CASE note (type C, #90001.03) by SETMEDHX^BMCRPC3
    # (BMCRPC3.m:135).
    #
    # The reply is not evidence: success is 1106 reading back as expected,
    # exactly one new CASE note with the sent text when a note was sent
    # (other new notes, someone else's, are ignored), and 1302, 401-412 and
    # the SNOMED CT term reading as before. Returns
    # { success: true, appointment: <1106 internal>, case_note_ien:, raw: }, or
    # { success: false, error:, message:, raw: } (message with the routine's
    # refusal text when it gave one) where error is :unverified (the
    # read-back cannot be read: the write may have landed, do not resend),
    # :partially_filed (it reads changed, but not as sent) or :not_filed
    # (nothing reads changed); or a refusal above.
    def record_follow_up(ien, appointment_on: nil, time: nil, case_note: nil)
      id = referral_ien(ien)
      return refusal(:invalid_ien, "not a referral IEN: #{ien.inspect}") unless id

      note = one_line(case_note)
      return refusal(:nothing_to_file, "give an appointment date, a case note, or both") if appointment_on.nil? && note.empty?
      raise ArgumentError, "time needs appointment_on" if appointment_on.nil? && !time.nil?
      raise ArgumentError, "appointment_on must be a Date" if appointment_on && !appointment_on.is_a?(Date)

      sent = appointment_on && "#{FilemanDateParser.format_date(appointment_on)}.#{time_digits(time)}"
      if appointment_on && !APPOINTMENT_RANGE.cover?(appointment_on)
        return refusal(:invalid_date, "appointment_on #{appointment_on} is outside 1106's range, 1995-01-01 to 2099-12-31")
      end

      with_referral_lock(id) { file_follow_up(id, sent, note) }
    end
    shape :record_follow_up, resource: "referrals", verb: "POST", path: "/referrals/follow-up"

    # record_follow_up from the first read on, the entry locked.
    def file_follow_up(id, sent, note)
      before = follow_up_record(id)
      refused = before[:error] ? before : follow_up_refusal(id, before)
      return refused if refused

      expected = sent || before[:appointment]
      unless expected.empty? || schwiday_date(expected)
        return refusal(:date_only_appointment, "referral #{id} 1106 reads #{expected.inspect}, a date with no time; " \
                                               "resent, BMC UPDATE REFERRAL would file it with a trailing dot")
      end

      result = bmc_scalar_result(:bmc_update_referral, *follow_up_params(id, before, expected, note))
      outcome = follow_up_outcome(before, follow_up_record(id), expected, note)
      return outcome.merge(raw: result[:raw]) if outcome[:success]

      outcome.merge(message: [ result[:message] || result[:error], outcome[:message] ].compact.join("; "), raw: result[:raw])
    end
    private :file_follow_up

    # record_status from the first read on, the entry locked.
    def file_status(id, status)
      entry = status_entry(id)
      return refusal(:unread, "DDR GETS ENTRY DATA gave no .15 row for referral #{id}") if entry.nil?
      return refusal(:not_found, "referral #{id} is not on file") if entry[:error]

      previous = filed_status(entry).to_s
      result = bmc_scalar_result(:bmc_referral_status_update, id, status)
      filed = filed_status(status_entry(id))
      outcome = { status: filed, previous_status: previous, raw: result[:raw] }
      if result[:code] == "0"
        message = "BMC REFERRAL STATUS UPDATE answered #{result[:raw].to_s.strip.inspect}: this broker session holds an " \
                  "earlier failed FileMan write (UPDTSTRF^BMCRPC3 keeps it queued) that every status update re-files, " \
                  "on any referral; close the session before filing again"
        return { success: false, error: :session_poisoned, message: message }.merge(outcome)
      end
      return { success: true }.merge(outcome) if filed == status

      if filed.nil?
        message = "sent, but referral #{id} .15 could not be read back: the status may have filed; read it before " \
                  "filing again, do not resend blindly"
        return { success: false, error: :unverified, message: message }.merge(outcome)
      end

      message = result[:error] || "referral #{id} .15 reads #{filed.inspect} after the update, not #{status.inspect}"
      { success: false, error: :not_filed, message: message }.merge(outcome)
    end
    private :file_status

    # The 30 positional parameters record_follow_up sends, REFIEN through CN.
    # SCHWIDAY carries the 1106 the call expects to read back.
    def follow_up_params(ien, state, appointment, note)
      schwiday = appointment.empty? ? "" : "#{state[:schedule_within_days]}^#{schwiday_date(appointment)}"
      flags = INCLUDE_FLAG_FIELDS.map { |field| state[:include_flags][field] }
      params = [ ien ] + Array.new(9, "") + [ "", schwiday ] + flags +
               [ "", "", "", "", state[:snomed_terms].first.to_s, note ]
      params + Array.new(UPDATE_PARAMETERS - params.size, "")
    end
    private :follow_up_params

    # What record_follow_up reads back, for one of the patient's referrals:
    # STATUS OF REFERRAL (.15, internal), the date of service it files (1106,
    # FileMan internal, e.g. "3261204.093"), and the referral's CASE notes
    # (#90001.03, type C), oldest first, as { ien:, date:, text: }, or nil
    # when DDR LISTER cannot list them all. Read with DDR GETS ENTRY DATA and
    # DDR LISTER, in the caller's option.
    #
    #   follow_up_state(dfn, ien) => { status:, appointment:, case_notes: }
    #
    # DDR GETS ENTRY DATA reads the referral by its IEN alone, so
    # follow_up_state takes the patient too and reads only a referral on the
    # patient's list (for_patient, BMC SEARCH REFERRAL with no filters, under
    # BMCRPC, as find does; rpms-rpc#919): nil for a referral the list does
    # not give, a referral not on file included, with only the list sent;
    # nil, with nothing sent, for a DFN or an IEN that is not a positive
    # integer.
    def follow_up_state(dfn, ien)
      id = referral_ien(ien)
      return nil unless id && positive_id?(dfn)
      return nil unless patients?(dfn, id)

      entry = DdrFileman.gets_entry(file: REFERRAL_FILE, iens: "#{id},", fields: ".15;1106", flags: "I")
      return nil if entry.nil? || entry[:error]

      fields = entry[:fields]
      {
        status: fields.dig(".15", :internal).to_s,
        appointment: fields.dig("1106", :internal).to_s,
        case_notes: case_notes(id)
      }
    end
    shape :follow_up_state, resource: "referrals", verb: "GET", path: "/patients/{dfn}/referrals/{ien}/follow-up-state"

    # CONSULTATION STATUS (1306) codes.
    CONSULTATION_STATUSES = { "P" => "PENDING", "R" => "REVIEWED" }.freeze

    # File who reviewed a referral's consultation, when, and its status
    # (CONSULTATION_STATUSES), through BMC CONSULTATION STATUS UPDATE:
    # UPCNRINF^BMCRPC3(RSLT,REFIEN,CONSULTBY,CONSULTDT,CONSULTSTATUS), which
    # files 1308, 1307 and 1306 of the referral (BMCRPC3.m:190-217).
    # reviewed_by is a NEW PERSON (#200) IEN; reviewed_at is a Time, sent as
    # MM/DD/YYYY@HH:MM because the routine requires a time (DT^DILF "RT").
    #
    # Returns { success:, message:, raw: }. A referral already reviewed with
    # that status is not filed again: the routine answers success with a
    # message naming who reviewed it and when. A status that is not a code,
    # or a reviewed_at that is not a Time, raises ArgumentError before
    # anything is sent (#877).
    def update_consultation_status(referral_ien, status:, reviewed_by:, reviewed_at:)
      raise ArgumentError, "status must be one of #{CONSULTATION_STATUSES.keys.join(', ')}; got #{status.inspect}" unless CONSULTATION_STATUSES.key?(status.to_s)

      result = bmc_scalar_result(:bmc_consultation_status_update, referral_ien.to_s, reviewed_by.to_s,
                                 fileman_time(reviewed_at, "%m/%d/%Y@%H:%M"), status.to_s)
      # "~`1^<patient> has already been reviewed by ..." is a message, not an IEN.
      result[:success] && result[:ien] ? result.merge(ien: nil, message: result[:ien]) : result
    end
    shape :update_consultation_status, resource: "referrals", verb: "PUT", path: "/referrals/{referral_ien}/consultation-status"

    # The referral purposes, sorted by term: GTREFTYP^BMCRPC3 lists the EHR
    # REFERRAL TYPE subset as CONCEPT^DESCRIPTION^TERM records in one node
    # (BMCRPC3.m:155-174). A purpose is a SNOMED CT concept, so its key is the
    # concept id, not an IEN: add files the concept and the term (SNMDCT,
    # SNMDPT). Rows are { concept_id:, description_id:, name: } (#877).
    PURPOSE_FIELDS = %i[concept_id description_id name].freeze

    def purposes
      rcis_rows(bmc_text(:bmc_purpose_of_referral_list), PURPOSE_FIELDS)
    end
    shape :purposes, resource: "referrals", verb: "GET", path: "/referrals/purposes"

    # The RCIS pick lists GTREFDT^BMCRPC5 sends in five nodes, in this order
    # (BMCRPC5.m:211-259), each opening "~`" (#877):
    #   icd_categories  RCIS ICD DIAGNOSTIC CATEGORY (#90001.51): IEN, DX
    #                   CATEGORY, ACTIVE DATE, INACTIVE DATE (external dates)
    #   cpt_categories  RCIS HCPCS/CPT CATEGORY (#90001.52): IEN, name
    #   purpose_texts   RCIS PURPOSE (#90001.58): IEN, text
    #   statuses        STATUS OF REFERRAL (.15) set of codes: code, name
    #   priorities      RCIS MEDICAL PRIORITIES (#90001.84): IEN, PRIORITY
    #                   CODE and DESCRIPTION joined by a space
    REFERENCE_SECTIONS = {
      icd_categories: %i[ien name active_date inactive_date],
      cpt_categories: %i[ien name],
      purpose_texts: %i[ien name],
      statuses: %i[code name],
      priorities: %i[ien name]
    }.freeze

    # The REFERENCE_SECTIONS as a Hash of row arrays, a section the build
    # sent empty as [].
    def reference_data
      sections = bmc_text(:bmc_reference_data).to_s.delete("\r\n").split(RcisWire::SIGIL, -1).drop(1)
      REFERENCE_SECTIONS.each_with_index.to_h do |(name, fields), i|
        [ name, rcis_rows(sections[i], fields) ]
      end
    end
    shape :reference_data, resource: "referrals", verb: "GET", path: "/referrals/reference-data"

    # PROV^BMCRPC4 answers one node, "-1^All~IEN^NAME~...": the "All"
    # entry is a picker option, not a user, so it is dropped (#210).
    def users_providers(*params)
      RcisWire.records(bmc_text(:bmc_users_providers, *params)).filter_map do |rec|
        ien, name = rec.split("^", 2)
        { ien: ien, name: name } if ien.to_i.positive?
      end
    end
    shape :users_providers, resource: "referrals", verb: "GET", path: "/referrals/users-providers"

    # Active holders of the PROVIDER key, { duz:, name: } each (PROV^ORQPTQ2,
    # ORQPTQ2.m:95-101). PROV(Y) takes no parameter: one sent anyway is "more
    # actual than formal parameters" (#364).
    def providers
      bmc_many(:bmc_providers)
    end
    shape :providers, resource: "referrals", verb: "GET", path: "/referrals/providers"

    # The pieces SRRFRDTO^BMCRPC1 sends for each referral type
    # (BMCRPC1.m:154-221). It searches a different file per type:
    #   C (CHS)                 VENDOR (#9999999.11): IEN, name, UEI, EIN,
    #                           EIN suffix, mail-to and remit-to (comma-joined)
    #   I (another IHS facility) LOCATION (#9999999.06): IEN, name, area,
    #                           service unit, code, inactive ("1" or "")
    #   O (other)               RCIS SPECIFIC PROVIDER (#90001.53): IEN, name
    #   N (in-house)            CLINIC STOP (#40.7): IEN, name, code
    REFERRED_TO_FIELDS = {
      "C" => %i[ien name uei ein ein_suffix mail_to remit_to],
      "I" => %i[ien name area service_unit code inactive],
      "O" => %i[ien name],
      "N" => %i[ien name code]
    }.freeze

    # Who a referral of +type+ (a REFERRED_TO_FIELDS key) can go to, matched
    # on +search+ from the start of the name. A type the routine has no
    # search for is refused before anything is sent (#877).
    def search_referred_to(search, type)
      fields = REFERRED_TO_FIELDS.fetch(type.to_s) do
        raise ArgumentError, "referral type must be one of #{REFERRED_TO_FIELDS.keys.join(', ')} (got #{type.inspect})"
      end
      rcis_rows(bmc_text(:bmc_search_referred_to, search.to_s, type.to_s), fields)
    end
    shape :search_referred_to, resource: "referrals", verb: "GET", path: "/referrals/referred-to"

    # The RCIS ROUTINE REFERRAL DEF (#90001.32) templates, { ien:, name: }
    # each (GTTMPLST^BMCRPC3, BMCRPC3.m:10-19); rcis_template_detail reads one.
    def rcis_templates
      rcis_rows(bmc_text(:bmc_rcis_template_list), %i[ien name])
    end
    shape :rcis_templates, resource: "referrals", verb: "GET", path: "/referrals/rcis-templates"

    def rcis_template_detail(template_ien, *params)
      bmc_text(:bmc_rcis_template_detail, template_ien.to_s, *params)
    end
    shape :rcis_template_detail, resource: "referrals", verb: "GET", path: "/referrals/rcis-templates/{template_ien}"

    def patient_eligibility_status(dfn, *params)
      in_context do
        DataMapper.bmc_patient_eligibility_status.fetch_one(dfn.to_s, *params)
      end
    end
    shape :patient_eligibility_status, resource: "referrals", verb: "GET", path: "/patients/{dfn}/referrals/eligibility-status"

    def patient_face_sheet(dfn, *params)
      bmc_text(:bmc_patient_face_sheet, dfn.to_s, *params)
    end

    # BMC PATIENT HEALTH SUMMARY runs EN^BQIRHS(DATA,DFN,SUMMTYP) and reads
    # SUMMTYP with no $G (BQIRHS+38), so the HEALTH SUMMARY TYPE (#9001015)
    # IEN is required: a DFN-only call dies LVUNDEF/<UNDEFINED> on either
    # engine before it builds anything (#448). health_summary_types lists
    # the IENs.
    def patient_health_summary(dfn, type_ien)
      bmc_text(:bmc_patient_health_summary, dfn.to_s, type_ien.to_s)
    end

    def health_summary_types(*params)
      bmc_many(:bmc_health_summary_type, *params)
    end
    shape :health_summary_types, resource: "referrals", verb: "GET", path: "/referrals/health-summary-types"

    def check_year_site_param(*params)
      bmc_scalar_result(:bmc_check_year_site_param, *params)
    end
    shape :check_year_site_param, resource: "referrals", verb: "GET", path: "/referrals/check-year-site-param"

    # Log a C32 print of a referral in its C32 PRINTED (#90001.6) multiple
    # through BMC ADD C32 PRINT LOG: ADDC32LG^BMCRPC3(RSLT,REFIEN,USERIEN,
    # RRINTDT) (BMCRPC3.m:58-71). user_ien defaults on the server to the
    # signed-on user (DUZ). printed_at is a Time, sent as MM/DD/YYYY@HHMM;
    # when it is not given the parameter is left off and the routine logs
    # the print as now (an empty date is refused: BMCRPC3.m:64). A time in
    # the future is logged as now too.
    #
    # Returns { success:, ien:, message:, raw: }; :ien is the new entry in
    # the multiple (#877).
    def add_c32_print_log(referral_ien, user_ien: nil, printed_at: nil)
      params = [ referral_ien.to_s, user_ien.to_s ]
      params << fileman_time(printed_at, "%m/%d/%Y@%H%M") if printed_at
      params.pop while params.size > 1 && params.last.empty?
      bmc_scalar_result(:bmc_add_c32_print_log, *params)
    end
    shape :add_c32_print_log, resource: "referrals", verb: "POST", path: "/referrals/c32-print-log"

    # NOT IMPLEMENTED — and honestly so (#217). The former binding,
    # BGOREF SET, is the personal REFUSALS writer (SET^BGOREF files
    # ^AUPNPREF via $$REFSET2^BGOUTL2 — BGOREF.m:8,29): "creating a
    # referral" was filing a refusal record. The real referral writer is
    # BMC ADD REFERRAL (SETREFRL^BMCRPC2), whose 39 positional formals
    # (referral date, type, IO/RO, ICD/CPT categories, purpose, priority,
    # …) cannot be honestly derived from this method's small params hash —
    # use {add} with the full BMC parameter list instead.
    def create(dfn, params)
      raise ArgumentError, "params must be a Hash" unless params.is_a?(Hash)
      return failure if invalid_id?(dfn)

      {
        success: false,
        error: :not_implemented,
        message: "Referral.create has no faithful RPC binding: BGOREF SET writes " \
                 "refusals, not referrals. Use Referral.add (BMC ADD REFERRAL = " \
                 "SETREFRL^BMCRPC2) with the full RCIS parameter list.",
        raw: nil
      }
    end

    private

    COMMENTS_FILE = "90001.03"
    SNOMED_FILE = "90001.22"

    # An update field as UPDREFRL takes it: an INCLUDE flag as Y or N.
    def update_value(name, value)
      return value.to_s unless INCLUDE_FIELDS.include?(name)
      return "" if value.nil?
      return value ? "Y" : "N" if [ true, false ].include?(value)

      raise ArgumentError, "Referral.update: #{name} is true or false; got #{value.inspect}"
    end

    # SCHED WI DAY: the days, then the expected begin date with its time.
    def schedule(days, expected_begin)
      return days.to_s if expected_begin.nil?

      "#{days}^#{fileman_time(expected_begin, '%m/%d/%Y@%H:%M')}"
    end

    # A Time in the external form a BMC routine parses with DT^DILF.
    def fileman_time(value, format)
      raise ArgumentError, "expected a Time; got #{value.inspect}" unless value.is_a?(Time) || value.is_a?(DateTime)

      value.strftime(format)
    end

    def failure
      { success: false, ien: nil, raw: nil }
    end

    def refusal(error, message)
      { success: false, error: error, message: message, raw: nil }
    end

    # The referral IEN as sent (stripped), or nil. invalid_id? alone passes
    # "1,2" and "+7" (to_i is 1 and 7), and the IEN goes into an IENS.
    def referral_ien(ien)
      id = ien.to_s.strip
      id unless invalid_id?(ien) || !id.match?(/\A[1-9]\d*\z/)
    end

    # FileMan's canonical time digits for "HH:MM": no colon, trailing zeros
    # dropped. 00:00 leaves none and is refused like a malformed time.
    def time_digits(time)
      hhmm = time.match(/\A([01]\d|2[0-3]):([0-5]\d)\z/) if time.is_a?(String)
      digits = hhmm ? hhmm.captures.join.sub(/0+\z/, "") : ""
      raise ArgumentError, "time must be HH:MM, 00:01 through 23:59: #{time.inspect}" if digits.empty?

      digits
    end

    # SCHWIDAY's "MM/DD/YYYY@digits" for a FileMan date/time, with the time
    # digits exactly as given; nil when it has no time part.
    def schwiday_date(internal)
      date, digits = internal.match(/\A(\d{7})\.(\d+)\z/)&.captures
      day = date && FilemanDateParser.parse_date(date)
      day && "#{day.strftime('%m/%d/%Y')}@#{digits}"
    end

    # The fields record_follow_up reads and resends, internal: .15, 1106,
    # 1302, 1303, 401-412, the SNOMED CT terms and the CASE notes (each nil
    # when its list cannot be read); or a refusal hash (with :error) when
    # the referral cannot be read (complete_entry) or is not on file.
    def follow_up_record(ien)
      entry = complete_entry(REFERRAL_FILE, ien, %w[.15 .34 1106 1302 1303] + INCLUDE_FLAG_FIELDS.sort)
      return refusal(:unread, "DDR GETS ENTRY DATA gave no reply, or not every requested row, for referral #{ien}") if entry.nil?
      return refusal(:not_found, "referral #{ien} is not on file") if entry[:error]

      internal = ->(field) { entry[:fields].dig(field, :internal).to_s }
      {
        status: internal.call(".15"),
        appointment: internal.call("1106"),
        schedule_within_days: internal.call("1302"),
        ehr_referral: internal.call("1303"),
        additional_info: internal.call(".34"),
        include_flags: INCLUDE_FLAG_FIELDS.to_h { |field| [ field, internal.call(field) ] },
        snomed_terms: snomed_terms(ien),
        case_notes: case_notes(ien)
      }
    end

    # Why record_follow_up must not send the update for this record, or nil.
    def follow_up_refusal(ien, state)
      status, linked, terms = state.values_at(:status, :ehr_referral, :snomed_terms)
      return refusal(:closed, "referral #{ien} is closed (status #{status}); BMC UPDATE REFERRAL would drop the date") if CLOSED_STATUSES.include?(status)
      return refusal(:linked_ehr_referral, "referral #{ien} is linked to EHR referral #{linked}; not supported") unless linked.empty?
      # UPDREFRL files ADDITIONAL INFO (.34) as 1 when any INCLUDE flag it is
      # sent is Y, else 0, on every call (BMCRPC2.m:243-244). The flags go back
      # as read, so a .34 that disagrees with them would be silently rewritten.
      additional = state[:include_flags].values.include?("Y") ? "1" : "0"
      unless [ additional, ("" if additional == "0") ].compact.include?(state[:additional_info])
        return refusal(:additional_info_would_change,
                       "referral #{ien} has ADDITIONAL INFO (.34) #{state[:additional_info].inspect}, which BMC UPDATE REFERRAL " \
                       "would rewrite as #{additional} from its INCLUDE flags")
      end
      return refusal(:unread, "DDR LISTER could not list referral #{ien}'s SNOMED CT terms") if terms.nil?
      return refusal(:several_snomed_terms, "referral #{ien} has #{terms.size} SNOMED CT terms; only one would be kept") if terms.size > 1

      refusal(:unread, "DDR LISTER could not list referral #{ien}'s CASE notes") if state[:case_notes].nil?
    end

    # What the read-back after the write says: { success: true, appointment:,
    # case_note_ien: } when it all filed as sent, else { success: false,
    # error: :unverified | :partially_filed | :not_filed, message: }. Any new
    # CASE note counts as a change, so a write that may have landed is never
    # reported :not_filed.
    def follow_up_outcome(before, after, appointment, note)
      unread = after[:error] ? after[:message] : %i[snomed_terms case_notes].find { |key| after[key].nil? }
      if unread
        return { success: false, error: :unverified,
                 message: "sent, but the read-back could not be read (#{FOLLOW_UP_FIELDS.fetch(unread, unread)}); do not resend" }
      end

      known = before[:case_notes].map { |n| n[:ien] }
      added = after[:case_notes].reject { |n| known.include?(n[:ien]) }
      sent = added.select { |n| n[:text].strip == note }
      changed = FOLLOW_UP_FIELDS.keys.reject { |key| key == :case_notes ? added.empty? : after[key] == before[key] }
      wrong = (changed & %i[schedule_within_days include_flags snomed_terms]).map { |key| "#{FOLLOW_UP_FIELDS[key]} changed" }
      wrong.unshift("1106 reads #{after[:appointment].inspect}, not #{appointment.inspect}") unless after[:appointment] == appointment
      wrong << "#{sent.size} new CASE notes with the sent text, expected 1" unless note.empty? || sent.size == 1
      return { success: true, appointment: after[:appointment], case_note_ien: (sent.first[:ien] unless note.empty?) } if wrong.empty?
      return { success: false, error: :not_filed, message: "nothing reads changed: #{wrong.join('; ')}" } if changed.empty?

      { success: false, error: :partially_filed,
        message: "#{changed.map { |key| FOLLOW_UP_FIELDS[key] }.join(', ')} changed, but #{wrong.join('; ')}" }
    end

    # STATUS OF REFERRAL (.15) internal, for record_status (complete_entry).
    def status_entry(ien)
      complete_entry(REFERRAL_FILE, ien, %w[.15])
    end

    # DDR GETS ENTRY DATA, flags "I", of `fields` of one entry, for a read
    # that gates or verifies a write: the parsed reply (with :error when
    # FileMan refused), or nil when there is no reply or it lacks the row of
    # any requested field. GETS with flags "I" answers a row for every
    # requested field, empty ones included (observed live), so a missing row
    # means the field was not read, not that it is empty.
    def complete_entry(file, ien, fields)
      entry = DdrFileman.gets_entry(file: file, iens: "#{ien},", fields: fields.join(";"), flags: "I")
      return entry if entry.nil? || entry[:error]

      entry if fields.all? { |field| entry[:fields].key?(field) }
    end

    # Run the block holding an incremental lock on ^BMCREF(ien) (DDR
    # LOCK/UNLOCK NODE, timeout 5, in the caller's option) and release it
    # however the block ends. A :locked refusal, with nothing else sent,
    # when the lock is not acquired (false on timeout, nil on no reply).
    #
    # The whole sequence holds the client's wire lock too (RpmsRpc.synchronize_wire,
    # a reentrant Monitor): M incremental locks are re-entrant within one broker
    # job, so the FileMan lock alone does not keep a second thread on the same
    # client from interleaving its own read, write and read-back with this one.
    def with_referral_lock(ien)
      RpmsRpc.synchronize_wire do
        node = "^BMCREF(#{ien})"
        unless DdrFileman.lock(node: node, timeout: 5) == true
          return refusal(:locked, "referral #{ien} is locked by another user or process (#{node}); try again later")
        end

        begin
          yield
        ensure
          DdrFileman.unlock(node: node)
        end
      end
    end

    # The .15 code a status_entry reply holds, or nil when it holds none.
    def filed_status(entry)
      return nil if entry.nil? || entry[:error]

      entry[:fields].dig(".15", :internal)&.to_s
    end

    # The referral's SNOMED CT terms (#90001.22 .01), or nil when DDR LISTER
    # fails, stops short (MORE) or sends no data section: [] means none.
    def snomed_terms(ien)
      listed = complete_list(DdrFileman.lister(file: SNOMED_FILE, iens: ",#{ien},", fields: "@;.01", flags: "IP"))
      listed && listed.map { |e| e[:pieces].first.to_s }.reject(&:empty?)
    end

    # CASE notes for one referral from RCIS COMMENTS (#90001.03): .01 date,
    # .03 referral, .05 type, text in field 1 (SETMEDHX^BMCRPC3, BMCRPC3.m:135-157).
    # Listed on the "AD" index of .03, as the routine's own reader does
    # (BMCRPC1.m:133); PART "7" also matches referral 70, so the screen stays.
    # Nil when DDR LISTER fails, stops short (MORE) or sends no data section,
    # or a note's text cannot be read: [] means the referral has none.
    def case_notes(ien)
      listed = complete_list(DdrFileman.lister(file: COMMENTS_FILE, fields: "@;.01;.03;.05", flags: "IP",
                                               xref: "AD", part: ien,
                                               screen: "I $P(^(0),U,3)=#{ien.to_i},$P(^(0),U,5)=\"C\""))
      return nil unless listed

      listed.map do |e|
        text = complete_entry(COMMENTS_FILE, e[:ien], %w[1])
        return nil if text.nil? || text[:error]

        { ien: e[:ien], date: e[:pieces][0], text: Array(text.dig(:fields, "1", :text)).join("\n") }
      end
    end

    # A DDR LISTER result's entries, or nil unless it is a whole list.
    def complete_list(listed)
      listed[:entries] unless listed.nil? || listed[:error] || listed[:more] || !listed[:data]
    end

    # One line, without the "~" the RCIS word-processing writer splits on.
    def one_line(text)
      text.to_s.gsub(/[\r\n]+/, " ").tr("~", "-").strip
    end

    # RCIS DIAGNOSIS (#90001.01) entry pieces, BMCRPC4.m:104-114.
    DIAGNOSIS_FIELDS = %i[ien icd_ien patient_dfn referral_ien type primary_secondary
                          narrative_ien icd_code narrative].freeze

    # Note sections by GETMEDHX tag (BMCRPC1.m:124-128): S (secondary
    # referral notes) is sent under B.
    NOTE_SECTIONS = { medical_history: "M", business_office: "B", case: "C" }.freeze

    def name_sections(record)
      sections = record.delete(:sections) || {}
      diagnoses = (sections["D"] || []).map { |pieces| DIAGNOSIS_FIELDS.zip(pieces).to_h }
      notes = NOTE_SECTIONS.transform_values do |tag|
        (sections[tag] || []).map { |pieces| note(pieces) }
      end
      record.merge(diagnoses: diagnoses, notes: notes)
    end

    # RFCMTIEN^CMDATE^REVIEWER^text, word-processing lines joined by "~"
    # (BMCRPC1.m:136-143).
    def note(pieces)
      ien, date, reviewer, *text = pieces
      { ien: ien, date: date, reviewer: reviewer, text: text.join("^").tr("~", "\n") }
    end

    # "JAN 10, 2001": SRCHREF converts its dates with DT^DILF (BMCRPC1.m:42-43).
    def external_date(date)
      FilemanDateParser.format_external_date(date)
    end

    def invalid_id?(value)
      value.nil? || value.to_s.strip.empty? || value.to_i <= 0
    end

    def positive_id?(value)
      value.to_s.match?(/\A[1-9]\d*\z/)
    end

    # Whether the referral is on the patient's list (for_patient, BMC SEARCH
    # REFERRAL with no filters): the binding find, print and follow_up_state
    # make before they read the referral (rpms-rpc#919).
    def patients?(dfn, ien)
      for_patient(dfn).any? { |row| row[:ien].to_s == ien.to_s }
    end

    # Bind BMCRPC for the duration of the block and restore the caller's
    # option afterward (a no-op round-trip-wise when BMCRPC is already bound).
    # Every wire-reaching path below goes through here.
    # True when the referral is on file with a REFERRAL # (.02), false when it
    # is not on file or has none, nil when DDR GETS ENTRY DATA gave no reply.
    def numbered?(ien)
      entry = DdrFileman.gets_entry(file: REFERRAL_FILE, iens: "#{ien},", fields: ".01;.02", flags: "I")
      return nil if entry.nil?
      return false if entry[:error]

      !entry[:fields].dig(".01", :internal).to_s.empty? && !entry[:fields].dig(".02", :internal).to_s.empty?
    end

    def in_context(&block)
      ContextScope.scoped(RpmsRpc.client, CONTEXT, &block)
    end

    # RCIS records ("~"-joined, "~`" sigils stripped; RcisWire.records) from
    # every line of +text+, each record's "^" pieces named by +fields+.
    def rcis_rows(text, fields)
      text.to_s.split(/\r\n|\r|\n/).flat_map { |line| RcisWire.records(line) }.map do |record|
        fields.zip(record.split("^", -1)).to_h
      end
    end

    # Whether +code+ is an ICD DIAGNOSIS (#80) .01, exactly. It reads the BA
    # index (the code and a blank), which answers at once; the B index that
    # SAVERD^BMCRPC5 walks (BMCRPC5.m:102) took 7 to 26 seconds a lookup on
    # the demo image. A read that fails raises.
    def icd_code_on_file?(code)
      code = code.to_s.strip
      return false if code.empty? || code.match?(/[\^|~`]/)

      listed = DdrFileman.lister(file: "80", fields: "@;.01", flags: "IP", xref: "BA", part: "#{code} ", max: "5")
      raise Client::RpcError, "DDR LISTER could not read ICD DIAGNOSIS (#80) for #{code}" if listed.nil? || listed[:error]

      listed[:entries].any? { |e| e[:pieces].first.to_s.strip == code }
    end

    def bmc_many(mapping_name, *params)
      in_context { DataMapper[mapping_name].fetch_many(*params.map(&:to_s)) }
    end

    def bmc_text(mapping_name, *params)
      in_context { DataMapper[mapping_name].fetch_text(*params.map(&:to_s)) }
    end

    def bmc_scalar_result(mapping_name, *params)
      in_context do
        raw = DataMapper[mapping_name].fetch_scalar(*params.map(&:to_s))
        result_from_raw(raw)
      end
    rescue RpmsRpc::Client::FrameTooLongError => e
      # A parameter the wire would mis-frame is refused before the write is sent
      # (#472; on a real session the context bind still goes out around it);
      # the writers answer { success:, raw: }, so say why in :error. This hash
      # carries :error, where a broker-side failure from result_from_raw
      # carries :message and :raw only. It stays apart: file_status reads
      # :error to tell a refused frame from the routine's own message (#480).
      { success: false, raw: nil, error: e.message }
    end

    def result_from_raw(raw)
      rcis = RcisWire.result(raw)
      return rcis.merge(raw: raw) if rcis

      line = raw.to_s.strip
      return { success: false, raw: raw } if line.empty?

      # Non-sigil success is exactly "1", "1^..." (a 1 followed by a caret), or a
      # bare positive integer (/\A[1-9]\d*\z/). Anything else fails closed (#210).
      success = line.start_with?("1^") || line.match?(/\A[1-9]\d*\z/)
      message = line.sub(/\A[01]\^/, "").strip
      { success: success, message: message.empty? ? nil : message, raw: raw }
    end
  end
end
