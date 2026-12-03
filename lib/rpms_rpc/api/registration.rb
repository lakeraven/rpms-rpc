# frozen_string_literal: true

require_relative "../mappings"
require_relative "agg"
require_relative "../shape"
require_relative "../context_scope"
require_relative "../fileman_date_parser"
require_relative "../server_clock"
require_relative "ddr_fileman"

module RpmsRpc
  # Patient registration on RPMS: delegation to the IHS AG package's own
  # registration RPCs, AGG ADD NEW PATIENT / AGG UPDATE PATIENT under the stock
  # option AGGRPC (RpmsRpc::Agg). It replaces a removed placeholder wire name
  # that never had a server implementation anywhere (docs/rpcs.md, BHDPTRPC
  # provenance notes).
  #
  # The AG capsule owns demographics filing into PATIENT (#2) and IHS PATIENT
  # (#9000001), the 41-multiple HRN, HL7 staging into ^XTMP("AGHL7"), the
  # ^AGPATCH register stamp, and the edit-check battery, so delegation
  # INHERITS that logic instead of drifting from it. (Verdict "delegate":
  # rpms-rpc#214, capture-verified.) The create goes through AG's "New
  # Patient" window, which carries tribe, classification, eligibility and
  # community as its own parameters (RpmsRpc::Agg::NEW_PATIENT_WINDOW;
  # rpms-rpc#297), so AG files them with everything else. Nothing is filed
  # around AG.
  #
  # ## The registration events AG's RPCs do not run (rpms-rpc#419)
  #
  # IHS registration runs events after an add or an edit. BPRM 6.0 calls
  # them itself (BMW.BSF.SP.AgPatientRegisterEvent and AgPatientUpdateEvent,
  # openrpms docs/bmw-bsf-sp-inventory.tsv). AGG ADD NEW PATIENT and AGG
  # UPDATE PATIENT run most of them through ^AGGEXPRT. A successful register
  # or update names the others in events_not_sent:, so a host can say they
  # were not sent rather than appear to have sent them:
  #
  #   :mpi_message             register. The MPI (patient index) message,
  #                            CREATMSG^AGMPIHLO and NOTIF^AGMPIHLO, is never
  #                            sent: no AGG routine calls ^AGMPIHLO, and
  #                            roll-and-scroll AG has the same calls commented
  #                            out (AG0.m:137-145).
  #   :registered_hl7_event    register, when nothing after the create runs
  #                            AG^AGHL7 (hrn_source :given, or clerk mode).
  #                            ADD^AGGEXPRT only stages
  #                            ^XTMP("AGHL7AG",site,DFN,"REGISTER")
  #                            (AGGEXPRT.m:9-14). Protocol AG REGISTER A
  #                            PATIENT fires the next time AG^AGHL7 runs: the
  #                            next AGG UPDATE PATIENT for any patient
  #                            (EDIT^AGGEXPRT, AGGEXPRT.m:28) or
  #                            roll-and-scroll AG's exit action (AGHL7.m:35).
  #                            A derived or temporary HRN is filed with AGG
  #                            UPDATE PATIENT in the same register call, which
  #                            fires it then: with REGISTER and UPDATE both
  #                            staged, AG^AGHL7 fires REGISTER (AGHL7.m:29-33,
  #                            :41).
  #   :registration_log_stamp  update. UPD^AGGPTUPD stamps #9000001 .03/.12
  #                            (AGGPTUPD.m:130-133) and writes no ^AGPATCH
  #                            entry: AG's log of patients registered or
  #                            edited, which UPDATE1^AGED writes (AGED.m:56)
  #                            and AG's registration reports walk
  #                            (AGGRPRT1.m:19-23).
  #
  # The rest runs: immunization auto-add (AUTOADD^BIPATE, AGGEXPRT.m:7), the
  # ^AGPATCH stamp on register (AGGPTADD.m:130) and the update HL7 event
  # (AGGEXPRT.m:28). Read from the FOIA source (Patient Registration GUI 1.0
  # patch 1, IHS Patient Registration 7.1). On the build, the two protocols
  # (#101) have no item and no subscriber, and the MPI subscribers AGMP MPI
  # REGISTRATION and UPGRADE are not defined, so a protocol firing reaches no
  # MPI subscriber and :mpi_message holds
  # (test/live/registration_protocol_subscribers_live_test.rb). The gem sends
  # none of these events itself: it ships no M.
  #
  # ## No composition path (rpms-rpc#409)
  #
  # The gem used to fall back, when AG did not answer, to a composition of
  # VAFC VOA ADD PATIENT (PATIENT #2) and the DDR FileMan family (the IHS
  # half). It is gone, under ADR 0008 rule 3: no RPMS build serves
  # VAFC VOA ADD PATIENT to a client. Stock RPMS lists it in no option's RPC
  # multiple, so both brokers refuse it outside the XUPROGMODE bypass
  # (CANRUN^CIANBACT, CHK^XQCS), and openrpms keeps it that way on purpose:
  # FIXDDRCX takes off the grants an earlier cut added and deletes the
  # LR REGISTRATION CONTEXT option it once created (openrpms#499, #500, #674,
  # docs/DEVIATIONS.md). Its reach class is no-context on every pinned build.
  # AG is on every RPMS baseline (rpms-rpc#407), and its AGGRPC option is how
  # RPMS registers a patient.
  #
  # ## What is stored for community (rpms-rpc#300)
  #
  # `community_ien:` + `community_since:` are filed through AG's window: AG
  # sets 1117 CURRENT RESIDENCE (the #9999999.05 pointer) and a #9000001.51
  # history entry, and derives 1118 CURRENT COMMUNITY from them. AG's window
  # has no free-text community parameter, so `community:` is never sent and is
  # always named in `unfiled:`, with or without the pointer.
  #
  # ## HRN handling (rpms-rpc#214)
  #
  # The client MUST NOT assign or enforce HRNs — HRN integrity is server
  # business logic. Two modes, selected by `Registration.hrn_mode`:
  #
  #   * :derive_from_dfn (DEFAULT, greenfield) — HRN := DFN. FileMan's IEN
  #     allocation IS the server-side atomic assigner, so the HRN is unique by
  #     construction with zero client logic and no race: create the patient,
  #     then file the returned DFN into the facility HRN field through AGG
  #     UPDATE PATIENT. (The DD input transform accepts 1-9 numeric digits —
  #     live-verified.)
  #
  #   * :clerk_supplied (legacy) — send the caller-supplied HRN with the create
  #     as a plain passthrough. NO client-side uniqueness is performed here.
  #
  # There is deliberately NO client-side HRN uniqueness/validation in either
  # mode (the PR #212 lineage's D-xref pre-check has been removed as
  # deprecated-by-design per #214).
  #
  # ## SOGI, MBI, sex, and insurance (rpms-rpc#418)
  #
  # Gender identity, sexual orientation, legal sex, patient sex (#2 .02),
  # and the Medicare Beneficiary Identifier have no stock RPC. They are
  # filed or read with DDR FILER, DDR LISTER, or DDR GETS ENTRY DATA under
  # CIAV VUECENTRIC. set_sex deletes #9000001 .23 when the sex changes and
  # that field is non-blank, then files #2 .02, then copies the sex onto
  # the MCR/MCD/RRE rows SEXELIG^AGUTL updates. That order deliberately
  # differs from AG2A, which files .02 interactively first, so a retry can
  # finish a half-done run. The end state on success matches AG2A. That
  # cascade is not a cross-reference on .02. Insurance billing order
  # (^AUPNICP via ^AGCAT)
  # and insurance-in-use (USED^AGUTILS) are not supported: no RPC reaches
  # those routines, and a raw FileMan write is not what they do.
  # `update(dfn, sex:)` still goes through AGG UPDATE PATIENT, which files
  # #2 .02 and does not call SEXELIG^AGUTL. See
  # docs/REGISTRATION_SCHEDULING_WRITES.md.
  module Registration
    extend self
    extend Shape::Declarable

    # HRN assignment mode — see the module doc / rpms-rpc#214.
    HRN_MODE_DERIVE = :derive_from_dfn # greenfield default: HRN := DFN
    HRN_MODE_CLERK  = :clerk_supplied  # legacy: caller-supplied passthrough

    @hrn_mode = HRN_MODE_DERIVE

    # Site-selectable HRN mode (default :derive_from_dfn). Module-level state
    # via `extend self`, so `Registration.hrn_mode = :clerk_supplied`.
    attr_accessor :hrn_mode

    # IHS PATIENT file (#9000001, ^AUPNPAT). Created against the PATIENT
    # (#2) DFN with DINUM=DFN / DLAYGO=9000001 (AUPNLK2.m:57); AG pairs
    # ^AUPNPAT(RECNO) with ^DPT(RECNO) 1:1 (AG71A1.m:138).
    PATIENT_FILE = "9000001"

    # #9000001 fields AG's "New Patient" window files (RpmsRpc::Agg) and
    # RpmsRpc::Tribal reads back. AUPNPAT field numbers are four-digit
    # (node 11 pieces) — real AG DR strings write them that way
    # (DR="1109////NONE;1110////NONE", AG2.m:19):
    #   1108 TRIBE OF MEMBERSHIP        (AGED2.m:385; pointer to ^AUTTTRI —
    #                                    read at $P(^AUPNPAT(DFN,11),U,8),
    #                                    AG2.m:16-19)
    #   1111 CLASSIFICATION/BENEFICIARY (AGED2.m:384; pointer to ^AUTTBEN —
    #                                    $P(^(11),U,11), AG2.m:31)
    #   1112 ELIGIBILITY STATUS         (AGED1.m:347; $P(^AUPNPAT(DFN,11),U,12),
    #                                    AG0.m:48; set of codes I/D/C/P per
    #                                    the live DD)
    #   1118 CURRENT COMMUNITY          (AGED1.m:354; free text per the live DD)
    # Field definitions confirmed against the live bcer-9.0-ydb DD in openrpms
    # docs/REGISTRATION_RPC_CONTRACTS.md §5.
    FIELD_TRIBE = "1108"
    FIELD_CLASSIFICATION = "1111"
    FIELD_ELIGIBILITY = "1112"
    FIELD_COMMUNITY = "1118"

    # AG windows used for delegation (file 9009068.3; see RpmsRpc::Agg). The
    # create goes through "New Patient", the window AG registers through; the
    # HRN update stays on "Mini Registration", where it was captured (#214).
    AGG_ADD_WINDOW = Agg::NEW_PATIENT_WINDOW
    AGG_WINDOW = Agg::DEFAULT_WINDOW

    # DDR FILER / DDR LISTER are registered on CIAV VUECENTRIC, the option a
    # CIA sign-on binds. Same option RpmsRpc::SchedulingSetup uses.
    CONTEXT = "CIAV VUECENTRIC"

    # IHS PATIENT HEALTH RECORD NO. multiple. Field .02 is the HRN. AG can
    # report a create or an HRN update as success and still leave this empty
    # (rpms-rpc#562); register reads it back before it reports success.
    HEALTH_RECORD_MULTIPLE = "9000001.41"
    HRN_NOT_ON_MULTIPLE =
      "the HRN is not on the patient's HEALTH RECORD NO. multiple (#9000001.41) after filing"
    HRN_UNREADABLE =
      "the patient's HEALTH RECORD NO. multiple (#9000001.41) could not be read back"

    # IHS PATIENT subfiles the SOGI and MBI tags write with UPDATE^DIE.
    # .01 on each dated subfile is DINUM (the date). Value multiples point at
    # the code files (#9999999.104 gender identity, #9999999.103 sexual
    # orientation). Legal-sex source points at #9000030.
    GENDER_IDENTITY_FILE = "9000001.9401"
    GENDER_IDENTITY_VALUE_FILE = "9000001.94011"
    SEXUAL_ORIENTATION_FILE = "9000001.9301"
    SEXUAL_ORIENTATION_VALUE_FILE = "9000001.93011"
    LEGAL_SEX_FILE = "9000001.9201"
    MBI_FILE = "9000001.44"
    # Code files the value multiples point at. Field 1 CODE is piece 2 of
    # the code file's 0 node. Each distinct value is read there before
    # anything is filed. $$GI^AUTSOGI / $$SO^AUTSOGI(val,"I") returns ""
    # for an unknown record. S9394^AUPNSOG3 always sets FDA field 2: the
    # text only when that CODE is OTH and the text is non-blank
    # ($$GI^AUTSOGI / $$SO^AUTSOGI(val,"C")), otherwise "".
    GENDER_IDENTITY_CODE_FILE = "9999999.104"
    SEXUAL_ORIENTATION_CODE_FILE = "9999999.103"
    OTHER_CODE = "OTH"
    # S9394 numbers the date row as placeholder 1 and the value rows after it.
    SOGI_VALUE_PLACEHOLDER = 2
    # #9000001.9201 field 1, the internal set. Names such as MALE are not
    # translated here: DDR FILER files internal values (DDR3.m:15,18).
    LEGAL_SEX_CODES = %w[M F X].freeze
    # PATIENT (#2) .02 SEX. Internal set M/F/U. Names such as MALE are not
    # translated: DDR FILER files internal values (DDR3.m:15,18).
    PATIENT_SEX_FILE = "2"
    PATIENT_SEX_FIELD = ".02"
    PATIENT_SEX_CODES = %w[M F U].freeze
    # #9000001 .23 SSN VERIFICATION STATUS. AG2A deletes it after filing
    # .02, when .02 changes and the field is non-blank (AG2A.m:58-64).
    # set_sex deletes it first, on that same predicate, then files .02.
    SSN_VERIFICATION_FIELD = ".23"
    # #9000001 9001 PREFERRED NAME: free text, 1 to 30 characters (its input
    # transform is K:$L(X)>30!($L(X)<1) X). AUPN*99.1*29 added it.
    PREFERRED_NAME_FIELD = "9001"
    PREFERRED_NAME_MAX = 30
    # SEXELIG^AGUTL writes these. index is the B xref (^AUPNMCR / ^AUPNMCD /
    # ^AUPNRRE). file/field is the FDA target. subfile means every .11
    # sub-entry of a B-index row whose .01 is the DFN; otherwise the field
    # is on that row itself.
    ELIGIBILITY_SEX = [
      { index: "9000003", file: "9000003.11", field: ".08", subfile: true }.freeze,
      { index: "9000004", file: "9000004", field: ".07", subfile: false }.freeze,
      { index: "9000005", file: "9000005.11", field: ".08", subfile: true }.freeze
    ].freeze
    # One B-index page. FROM is exclusive, so the walk starts at DFN - 1.
    # A truncated page that has not walked past this DFN cannot be resumed:
    # LIST^DIC's IEN half does not fit in a flat DDR parameter.
    ELIGIBILITY_B_MAX = 100

    # attrs (FileMan-external values unless noted):
    #
    #   name:               "LAST,FIRST MIDDLE SUFFIX" (split at the first
    #                       comma), or name_last:/name_first:/name_middle:/
    #                       name_suffix: pieces
    #   dob:                Date/Time (formatted MM/DD/YYYY) or external string
    #   sex:                "F"/"M" or "FEMALE"/"MALE"
    #   ssn:                9 digits, or nil/"" for none
    #   hrn:                caller-supplied HRN — used ONLY in the
    #                       :clerk_supplied legacy mode (see hrn_mode); the
    #                       greenfield default derives HRN := DFN and ignores
    #                       this. Never client-validated for uniqueness (#214).
    #   tribe:/classification:
    #                       pointer IENs (#9999999.03 / #9999999.25); AG files
    #                       them internal
    #   eligibility_status: the set code or its name
    #   community_ien:/community_since:
    #                       the COMMUNITY (#9999999.05) IEN and the date the
    #                       patient moved there (Date/Time, MM/DD/YYYY, or
    #                       :birth for the date of birth; any other value
    #                       raises). AG stores the community as a pointer
    #                       (1117) plus a dated history entry (#9000001.51)
    #                       and derives the text (1118) from them, so the two
    #                       go together
    #   no_ssn_reason:      PATIENT .0906 PSEUDO SSN REASON when there is no
    #                       SSN (R refused to provide, S unknown/follow-up
    #                       required, N no SSN assigned), sent as AGGNOSSN
    #   allow_duplicate:    only literal true permits adding after the caller
    #                       reviews AG's name/DOB candidates. Lookup failures
    #                       and invalid identity cannot be overridden.
    #   reviewed_dfns:      the candidate DFNs a person reviewed. The add is
    #                       filed only when every candidate this call's own
    #                       lookup returns is among them; otherwise
    #                       :duplicate_identity with the fresh candidates, so a
    #                       match that appeared after review is never filed
    #                       past (#494). Given, allow_duplicate is ignored.
    #                       KNOWN GAP (#494, Ryan 2026-11-24): nothing holds a
    #                       lock between this call's lookup and AGG ADD NEW
    #                       PATIENT. ADD^AGGPTADD takes none, and AGG LOCK
    #                       PATIENT locks an existing DFN, not an identity
    #                       (AGGLOCK.m:40-41), so two clerks registering the
    #                       same new person at the same moment can still file
    #                       two charts. The duplicate check finds the second on
    #                       its next lookup.
    #   hrn_source:         where the HRN comes from, for this registration:
    #                       :derive (HRN := DFN), :temporary (AG's next
    #                       T-number, as IHS scheduling's mini-registration
    #                       assigns, Agg.temporary_hrn) or :given (hrn:, which
    #                       AG's own HRN check refuses when another patient
    #                       holds it at this facility, AGGWVAL.m:101-111).
    #                       Absent, hrn_mode decides, as before.
    #
    # The duplicate lookup runs on the BmxClient a surrounding
    #   Registration.with_lookup_client(bmx) { ... } scoped, signed on as the
    #   same user as RpmsRpc.client. Over CIA an M error inside AGG LOOKUP
    #   PATIENTS answers the same bytes as a genuine no-match (ERR^AGGPTLKP
    #   writes the $C(31) DONE writes, AGGPTLKP.m:73 and :170; its only signal,
    #   BMXSEC, reaches a BMX client alone), so a CIA session cannot verify the
    #   lookup itself (rpms-rpc#609). When RpmsRpc.client is a CiaClient and no
    #   lookup client is scoped, registration answers :identity_unverifiable
    #   and sends nothing. When RpmsRpc.client speaks BMX it runs the lookup
    #   itself. The add and every other call stay on RpmsRpc.client. A lookup
    #   client signed on as another user (DUZ), or bound to another division
    #   or division list, is :identity_unverifiable and nothing is sent.
    #
    # Returns:
    #   { success: true, dfn:, created: true, hrn: }    — registered; hrn: is
    #                                                     the number filed (nil
    #                                                     in clerk mode with
    #                                                     no hrn:, which sends
    #                                                     no read-back). When an
    #                                                     HRN was filed, success
    #                                                     means that number was
    #                                                     read back from the
    #                                                     patient's HEALTH RECORD
    #                                                     NO. multiple
    #                                                     (#9000001.41). On the
    #                                                     pinned build a sign-on
    #                                                     whose division points
    #                                                     at a missing
    #                                                     INSTITUTION reported
    #                                                     success while filing
    #                                                     nothing (rpms-rpc#562).
    #
    #   Success also carries events_not_sent: [:mpi_message], with
    #   :registered_hl7_event after it when no HRN update follows the create
    #   (hrn_source :given, or clerk mode). See the module doc (rpms-rpc#419).
    #
    #   A derived HRN (no hrn:) is filed after the create with .02///, past the
    #   input transform, so it is first put to HRN^AGGWVAL with the new DFN, as a
    #   given hrn: is before the create. One another patient holds at this
    #   facility returns :hrn_already_assigned (with dfn:; the chart exists and
    #   no HRN is filed); a check with no answer returns :hrn_file_failed
    #   (rpms-rpc#610).
    #   { success: false, error: Symbol, message: }     — rejected; error is
    #     :duplicate_identity (includes candidate_dfns), :identity_unverifiable,
    #     :agg_rejected / :hrn_file_failed / :hrn_already_assigned (with dfn:), or (with field:) :agg_invalid,
    #     AG's own field check refused it, or :validation_unavailable, AG gave
    #     that check no answer; neither files anything. :hrn_file_failed is
    #     also the read-back: #9000001.41 does not hold the filed HRN, or that
    #     multiple could not be read. The DFN is included; the patient exists.
    #   nil                                             — no add response
    #
    #   { success: false, error: :frame_too_long, message: } — a value is over
    #     the wire's framing limit (XWB 999 bytes, BMX 512), so the call that
    #     carries it was not sent: AG's field check, the duplicate lookup or
    #     the add. Nothing is filed. Every call after the add carries only the
    #     new DFN and its HRN (#480). The message names the limit, never the
    #     value.
    #
    # It sends what AG's window takes and files nothing around it. A value
    # AG's window has no parameter for is not sent, and the result names it,
    # so a caller cannot mistake it for filed (rpms-rpc#297):
    #
    #   unfiled: [:community]     free-text community: with no community_ien:
    #   unfiled: [:extra_fields]  the removed composition path's escape hatch
    #
    # `unfiled:` is absent when everything given was sent. The pre-add lookup
    # must answer in AGGRPC; a bind/read failure is :identity_unverifiable.
    # No availability probe or alternative write path is attempted (#409).
    # Name/DOB lookup candidates are conservative: sex is not returned, and
    # a different DOB does not prove a same-name add cannot resolve a chart.
    # See docs/REGISTRATION_SAFETY.md for limits of this two-RPC preflight.
    def register(attrs)
      register_via_agg(attrs)
    end

    # Run the block with +client+ as the client Registration's duplicate lookup
    # runs on (see register), for this fiber and the fibers and threads it
    # starts, as RpmsRpc.with_client scopes RpmsRpc.client. +client+ must be a
    # signed-on BmxClient; anything else raises ArgumentError before the block
    # runs. Scopes nest and restore, including when the block raises.
    def with_lookup_client(client)
      require_relative "../bmx_client"
      unless client.is_a?(RpmsRpc::BmxClient) && client.authenticated?
        raise ArgumentError, "the lookup client must be a signed-on RpmsRpc::BmxClient"
      end

      previous = Fiber[LOOKUP_CLIENT_KEY]
      Fiber[LOOKUP_CLIENT_KEY] = client
      begin
        yield client
      ensure
        Fiber[LOOKUP_CLIENT_KEY] = previous
      end
    end

    LOOKUP_CLIENT_KEY = :rpms_rpc_registration_lookup_client
    private_constant :LOOKUP_CLIENT_KEY
    shape :register, resource: "registrations", verb: "POST", path: "/registrations"

    # Create via AGG ADD NEW PATIENT, then file the HRN per hrn_mode. Prefer a
    # short broker session per registration (AG routines leak locals into long
    # sessions — see Agg).
    def register_via_agg(attrs)
      lookup = duplicate_lookup_client(Fiber[LOOKUP_CLIENT_KEY])
      return identity_unverifiable(LOOKUP_NEEDS_BMX) if lookup == :cia_only
      return identity_unverifiable(LOOKUP_OTHER_USER) if lookup == :other_user

      source = hrn_source(attrs)
      params = agg_add_params(attrs)
      invalid = validate_identity(params)
      return invalid if invalid

      # A given HRN rides the create call (the capsule files it into the
      # 41-multiple). Otherwise none is sent: HRN := DFN, or a temporary
      # number, is filed afterward, below.
      params["AGGPTHRN"] = attrs[:hrn].to_s.strip if source == :given

      # Validate all values before lookup: a parameter delimiter in even an
      # IHS field must not replace the identity after it has been checked.
      Agg.encode_parms(params)
      refused = validate_fields(params)
      return refused if refused

      duplicate = duplicate_identity(params, allow_duplicate: attrs[:allow_duplicate],
                                     reviewed_dfns: attrs[:reviewed_dfns], lookup_client: lookup)
      return duplicate if duplicate

      created = Agg.add_patient(window: AGG_ADD_WINDOW, params: params)
      return created unless created && created[:success]

      dfn = created[:dfn]
      hrn = case source
      when :given then params["AGGPTHRN"]
      when :none then nil
      else file_hrn(dfn, source)
      end
      return hrn if hrn.is_a?(Hash)

      # :none filed no HRN. Every other source has one only when #9000001.41
      # .02 reads it back; AG's own success flag is not that evidence.
      unless source == :none
        failed = confirm_hrn_filed(dfn, hrn)
        return failed if failed
      end

      result = { success: true, dfn: dfn, created: true, hrn: hrn, events_not_sent: register_events_not_sent(source) }
      with_unfiled(result, agg_unsent(attrs))
    rescue Client::FrameTooLongError => e
      # AG's field check or the duplicate lookup could not be framed (#472);
      # the add answers its own refusal (Agg). Both come before the add.
      { success: false, error: :frame_too_long, message: e.message }
    end
    shape :register_via_agg, resource: "registrations", verb: "POST", path: "/registrations/via-agg"

    # -- Patient update through AG (rpms-rpc#381) -----------------------------
    #
    # An edit goes through AG's own update RPC, AGG UPDATE PATIENT
    # (UPD^AGGPTUPD, AGGPTUPD.m:4), under AG's edit lock (Agg.editing), the
    # way a create goes through AGG ADD NEW PATIENT. AG decides what can be
    # edited: UPD takes a window name and that window's parameter names, never
    # field numbers. It refuses a name outside the window's "AC" index
    # (AGGPTUPD.m:48-49), and each name files at most one field, a field of
    # the window's file or of its secondary file (AGGPTUPD.m:20-22,62,74).
    # After filing, it stamps #9000001 .03/.12 and runs EDIT^AGGEXPRT
    # (AGGPTUPD.m:130-133). DDR FILER is not used: the owning package's RPC
    # edits its records.
    #
    # Each attribute below is one parameter of one AGG WINDOW DEFINITION
    # (#9009068.3) entry, as test/fixtures/agg/update_patient_windows.tsv
    # extracts it from the FOIA export. An update sends one AGG UPDATE
    # PATIENT call per window it touches.
    #
    #   attribute           window           parameter  type  files
    #   name                Personal Detail  PTNAME     X     #2 .01 (LAST,FIRST MIDDLE)
    #   dob                 Personal Detail  AGGPTDOB   D     #2 .03
    #   sex                 Personal Detail  AGGPTSEX   C     #2 .02
    #   ssn                 Personal Detail  AGGPTSSN   X     #2 .09
    #   marital_status      Personal Detail  AGGPTMAR   T     #2 .05
    #   birth_city          Personal Detail  AGGPTPBC   X     #2 .092
    #   birth_state         Personal Detail  AGGPTPBS   T     #2 .093
    #   religion            Personal Detail  AGGPTRLG   T     #2 .08
    #   employer            Personal Detail  AGGPTEPL   T     #9000001 .19
    #   employment_status   Personal Detail  AGGEMSTS   C     #9000001 .21
    #   address_line1..3    Address          AGGPTAD1-3 X     #2 .111-.113
    #   city                Address          AGGPTCTY   X     #2 .114
    #   state               Address          AGGPTSTE   T     #2 .115
    #   zip                 Address          AGGPTZIP   X     #2 .116 or .1112
    #                                                         (PTZP^AGGUL2,
    #                                                         AGGUL2.m:227-234)
    #   phone_home          Address          AGGPTHPH   X     #2 .131
    #   phone_work          Address          AGGPTWPH   X     #2 .132
    #   phone_other         Address          AGGPTOPH   X     #9000001 1801
    #   email               Address          AGGPTEML   X     #9000001 1802
    #                                                         (+ 9000001.82
    #                                                         history,
    #                                                         EML^AGGUL1)
    #   community_ien       Address          AGGPTCOM   T     #9000001 1117
    #                                                         (+ 1118 text,
    #                                                         AGGPTUPD.m:92-93)
    #   community_since     Address          AGGPTCDT   X     #9000001.51 entry
    #                                                         (COMM^AGGPTADD)
    #   tribe               Eligibility      AGGPTTRI   T     #9000001 1108
    #   classification      Eligibility      AGGPTCLB   T     #9000001 1111
    #   eligibility_status  Eligibility      AGGPTELG   C     #9000001 1112
    #   blood_quantum       Eligibility      AGGPTBLQ   X     #9000001 1110
    #   tribe_quantum       Eligibility      AGGPTTRQ   X     #9000001 1109
    #   enrollment_number   Eligibility      AGGPTTEN   X     #9000001 .07
    #
    # Value forms are AG's (AGGPTUPD.m:50-56): D is an external date that
    # AG converts ($$DATE^AGGUL1, %DT "TS"), so a Date goes as MM/DD/YYYY; C
    # is the choice name (MALE/FEMALE; DIRECT ONLY or the code D); T is the
    # pointed-to IEN, filed internal; X is the text. An empty string clears
    # a field that has a value: UPD turns it into "@" (AGGPTUPD.m:63-64).
    UpdateAttribute = Struct.new(:window, :parameter, :file, :field, :form)

    WINDOW_PERSONAL_DETAIL = "Personal Detail" # #9009068.3 entry 1
    WINDOW_ADDRESS = "Address"                 # #9009068.3 entry 2
    WINDOW_ELIGIBILITY = "Eligibility"         # #9009068.3 entry 3

    UPDATE_ATTRIBUTES = {
      dob:                UpdateAttribute.new(WINDOW_PERSONAL_DETAIL, "AGGPTDOB", "2", ".03", :date),
      sex:                UpdateAttribute.new(WINDOW_PERSONAL_DETAIL, "AGGPTSEX", "2", ".02", :sex),
      ssn:                UpdateAttribute.new(WINDOW_PERSONAL_DETAIL, "AGGPTSSN", "2", ".09", :ssn),
      marital_status:     UpdateAttribute.new(WINDOW_PERSONAL_DETAIL, "AGGPTMAR", "2", ".05", :pointer),
      birth_city:         UpdateAttribute.new(WINDOW_PERSONAL_DETAIL, "AGGPTPBC", "2", ".092", :text),
      birth_state:        UpdateAttribute.new(WINDOW_PERSONAL_DETAIL, "AGGPTPBS", "2", ".093", :pointer),
      address_line1:      UpdateAttribute.new(WINDOW_ADDRESS, "AGGPTAD1", "2", ".111", :text),
      address_line2:      UpdateAttribute.new(WINDOW_ADDRESS, "AGGPTAD2", "2", ".112", :text),
      address_line3:      UpdateAttribute.new(WINDOW_ADDRESS, "AGGPTAD3", "2", ".113", :text),
      city:               UpdateAttribute.new(WINDOW_ADDRESS, "AGGPTCTY", "2", ".114", :text),
      state:              UpdateAttribute.new(WINDOW_ADDRESS, "AGGPTSTE", "2", ".115", :pointer),
      zip:                UpdateAttribute.new(WINDOW_ADDRESS, "AGGPTZIP", "2", nil, :text),
      phone_home:         UpdateAttribute.new(WINDOW_ADDRESS, "AGGPTHPH", "2", ".131", :text),
      phone_work:         UpdateAttribute.new(WINDOW_ADDRESS, "AGGPTWPH", "2", ".132", :text),
      phone_other:        UpdateAttribute.new(WINDOW_ADDRESS, "AGGPTOPH", PATIENT_FILE, "1801", :text),
      email:              UpdateAttribute.new(WINDOW_ADDRESS, "AGGPTEML", PATIENT_FILE, "1802", :text),
      community_ien:      UpdateAttribute.new(WINDOW_ADDRESS, "AGGPTCOM", PATIENT_FILE, "1117", :pointer),
      community_since:    UpdateAttribute.new(WINDOW_ADDRESS, "AGGPTCDT", PATIENT_FILE, nil, :date_moved),
      name:               UpdateAttribute.new(WINDOW_PERSONAL_DETAIL, "PTNAME", "2", ".01", :name),
      religion:           UpdateAttribute.new(WINDOW_PERSONAL_DETAIL, "AGGPTRLG", "2", ".08", :pointer),
      employer:           UpdateAttribute.new(WINDOW_PERSONAL_DETAIL, "AGGPTEPL", PATIENT_FILE, ".19", :pointer),
      employment_status:  UpdateAttribute.new(WINDOW_PERSONAL_DETAIL, "AGGEMSTS", PATIENT_FILE, ".21", :choice),
      tribe:              UpdateAttribute.new(WINDOW_ELIGIBILITY, "AGGPTTRI", PATIENT_FILE, FIELD_TRIBE, :pointer),
      classification:     UpdateAttribute.new(WINDOW_ELIGIBILITY, "AGGPTCLB", PATIENT_FILE, FIELD_CLASSIFICATION, :pointer),
      eligibility_status: UpdateAttribute.new(WINDOW_ELIGIBILITY, "AGGPTELG", PATIENT_FILE, FIELD_ELIGIBILITY, :choice),
      blood_quantum:      UpdateAttribute.new(WINDOW_ELIGIBILITY, "AGGPTBLQ", PATIENT_FILE, "1110", :text),
      tribe_quantum:      UpdateAttribute.new(WINDOW_ELIGIBILITY, "AGGPTTRQ", PATIENT_FILE, "1109", :text),
      enrollment_number:  UpdateAttribute.new(WINDOW_ELIGIBILITY, "AGGPTTEN", PATIENT_FILE, ".07", :text)
    }.freeze

    # UPD turns an empty value into "@" and files it internal (AGGPTUPD.m:63,
    # 124), with no required-field check: an empty name, sex or date of birth
    # would delete the field. They are refused before anything is sent.
    UNCLEARABLE = UPDATE_ATTRIBUTES.values_at(:name, :sex, :dob).freeze

    # Raised before anything is sent when an update names something AG's
    # update windows do not file.
    class AttributeNotOfferedError < RpmsRpc::Error; end

    # Fields no AG window files (the FOIA AGG WINDOW DEFINITION export has
    # none of them in any window), by the attribute a caller might reach for.
    NOT_OFFERED = {
      phone_cell: "#2 .134 PHONE NUMBER [CELLULAR] is in no AG window; AG keeps a second " \
                  "number on #9000001 1801 (phone_other:)",
      pager: "#2 .135 PAGER NUMBER is in no AG window",
      community: "#9000001 1118 CURRENT COMMUNITY is not filed directly: AG sets it from " \
                 "community_ien: (AGGPTUPD.m:92-93)"
    }.freeze

    # Why a field-number edit has no attribute, for the migration message.
    FIELD_NOT_OFFERED = {
      [ "2", ".133" ] => "AG keeps email on #9000001 1802: use email:",
      [ "2", ".134" ] => NOT_OFFERED[:phone_cell],
      [ "2", ".135" ] => NOT_OFFERED[:pager],
      [ PATIENT_FILE, "1118" ] => NOT_OFFERED[:community]
    }.freeze

    # Update a patient through AG. attrs are the UPDATE_ATTRIBUTES keys; a
    # nil value is not sent and "" clears. community_ien: and
    # community_since: go together, as for register (AG files the
    # community with the date moved), and community_since: takes :birth
    # when dob: is given.
    #
    # Raises AttributeNotOfferedError for phone_cell:, pager:, community:
    # and the removed patient_fields:/ihs_fields: hashes (its message maps
    # each field number to its attribute), and ArgumentError for any other
    # unknown attribute or a malformed value, all before sending anything.
    #
    # Returns:
    #   { success: true, dfn:, events_not_sent: [:registration_log_stamp] }
    #     UPD writes no ^AGPATCH stamp; see the module doc (rpms-rpc#419)
    #   { success: false, error: :invalid_dfn / :no_fields, message: }
    #     (:invalid_dfn also when AG finds no #2 or #9000001 entry to lock)
    #   { success: false, error: :lock_failed, message: }  AG's lock is held
    #     elsewhere (the message names who) or did not answer; retryable
    #   { success: false, error:, window:, message:, filed_windows: [...] }
    #     the first window not filed, with Agg's error: :agg_rejected (AG
    #     refused it), :agg_empty_reply (AG's reply carried no record) or
    #     :frame_too_long (a value is over the wire's framing limit, so the
    #     window was not sent; message names the limit, never the value).
    #     Each window is its own AGG UPDATE PATIENT call, so the windows
    #     before it are filed (#480).
    #   { success: false, error: :frame_too_long, message:, filed_windows: [] }
    #     a value AG checks is itself over the limit, so its check was not
    #     sent and nothing is locked or filed
    #   nil  no broker reply to an AGG UPDATE PATIENT call
    #
    # Before anything is locked or filed, each value a window checks is run
    # through AG's own check, AGG WINDOW DATA VALIDATION, as AG's client does
    # (UPDATE_VALIDATIONS). A refusal is
    #   { success: false, error: :agg_invalid, field: <attribute>, message: AG's message }
    # and a check RPMS gives no answer to is :validation_unavailable; in both
    # cases nothing is filed.
    def update(dfn, **attrs)
      params_by_window = update_params(attrs)
      dfn = dfn.to_i
      return { success: false, error: :invalid_dfn, message: "a positive DFN is required" } if dfn <= 0
      return { success: false, error: :no_fields, message: "no attributes to update" } if params_by_window.empty?

      refused = validate_update(dfn, params_by_window)
      return refused if refused

      Agg.editing(dfn: dfn) { update_windows(dfn, params_by_window) }
    rescue Client::FrameTooLongError => e
      # AG's check of a value could not be framed (#472). A window that cannot
      # be framed is Agg's refusal, reported by update_windows.
      { success: false, error: :frame_too_long, message: e.message, filed_windows: [] }
    end
    shape :update, resource: "registrations", verb: "PUT", path: "/patients/{dfn}/registrations"

    # File a gender-identity row. SETGI^AUPNSOGI reaches SETGI/S9394^AUPNSOG3,
    # which UPDATE^DIE's #9000001.9401 (.01 DATE, DINUM; 2 OTHER) and
    # #9000001.94011 (.01 pointer to #9999999.104). No #8994 entry reaches
    # SETGI (rpms-rpc#418, resolution 2), so this is DDR FILER (FILEC^DDR3,
    # DDR3.m:14-18) under CIAV VUECENTRIC. FileMan xrefs AGI1/AGI2 still fire.
    #
    # Each distinct value is checked against #9999999.104 before the date
    # rows are listed. SETGI passes the value through $$GI^AUTSOGI(val,"I"),
    # which returns "" for an unknown record and then files nothing for it.
    # This method reads field 1 CODE with DDR GETS ENTRY DATA (iens
    # "<ien>,", fields "1", flags "I") whether or not other is given. A
    # genuine [ERROR] reply means the code does not exist: { success:
    # false, error: :invalid } and nothing is filed, including no date-row
    # lookup. A reply with neither [Data] nor [ERROR] and no field rows
    # (malformed: true) is checked before that and is :lookup_failed; the
    # message names the file and field, the same way read_internal_field
    # does. A nil reply is :lookup_failed. DDR GETS returns a row even for
    # an empty field, so a "[Data]" reply with no row for field 1 is
    # :lookup_failed too, and nothing is filed (no DDR LISTER, no DDR
    # FILER), whether or not other is given. The same reads decide OTHER.
    #
    # S9394^AUPNSOG3 always sets FDA(SF,IENS,2)=OTH. OTH is "" unless a
    # chosen value's CODE is OTH and the text is non-blank. This method
    # always carries field 2 on the ADD call: that text, or "" (which
    # clears text already stored on the date). other text when no chosen
    # value's CODE is OTH is :invalid and files nothing. Field 1 is piece
    # 2 of the code file's 0 node ($$GI^AUTSOGI(val,"C")). DDR GETS of
    # field .02 errors: ^DD(9999999.104,.02) does not exist.
    #
    # The date IENS is $S($D(^AUPNPAT(PAT,94,EDT)):EDT,1:"+1") (S9394).
    # This method lists the date rows with DDR LISTER (iens ",<dfn>,",
    # fields "@;.01I", flags "IP"). A missing date and an existing date
    # are both one DDR FILER call in mode ADD (UPDATE^DIE).
    # S9394^AUPNSOG3 makes two UPDATE^DIE calls (the header, then the
    # values and the deletes). This gem makes one, so a refused add
    # cannot follow a delete. FILE^DIE (mode EDIT) rejects "+n"
    # placeholders ("The IENS '+2,3260115,990042,' is syntactically
    # incorrect.") after that same call's "@" rows have already deleted
    # the old value sub-entries, so an existing date is never mode EDIT
    # and the deletes are never filed apart from the adds. No such row,
    # including an empty [Data] (entries [], error false), is header IENS
    # "+1,<dfn>," with placeholder 1 DINUM'd to the date (DDR3.m:12-13).
    # A row whose first piece equals the requested FileMan date is header
    # IENS "<fmdate>,<dfn>," (the stored subscript, no placeholder). A nil
    # reply, [Errors], or a reply with no [Data] line on the date list or
    # the value list is :lookup_failed and files nothing. "[Data]" with no
    # rows stays an empty list (a missing date, or no value sub-entries).
    # DDR GETS ENTRY DATA cannot make
    # the date check: GETS on a missing entry replies error: true, the
    # same reply as a failed read.
    #
    # Value sub-entries are DINUM'd to the code IEN. S9394 files
    # FDA(SF,"?+"_CNT_IENS,.01) with RES(CNT) equal to the code, and
    # G9394^AUPNSOG2 reads the value from the sub-entry subscript, so a
    # subscript of 1 is the wrong code. Placeholders 2, 3, ... are pinned
    # to each value's IEN. A repeated value is filed once. On an existing
    # date the value multiple is listed (DDR LISTER, .01I). A sub-entry
    # whose .01 is not in the new list is "<code>,<fmdate>,<dfn>," with
    # .01 "@". A code that is not already stored is "+n,<fmdate>,<dfn>,"
    # DINUM'd to that code. A code already stored is not re-added. Those
    # rows ride in the same ADD call as the header.
    #
    # SETGI's code translation and defaults do not run: values are internal
    # IENs, and an omitted date is the server's today (ORWU DT, read after
    # the other checks) only because this method sends it.
    # Returns { success: true }, { success: false, error: :invalid /
    # :lookup_failed / :filer_failed, message: }, or nil when DDR FILER
    # gives no reply. A FILER reply with no [Data] marker is :filer_failed
    # because filer success is false. A bad DFN, an empty value list, a
    # non-integer value, or other text that after strip contains "^", a
    # control character, or is exactly "@" sends no RPC. Ordinary other
    # text still files.
    def set_gender_identity(dfn, values:, other: nil, date: nil)
      ready = prepare_sogi(dfn, values: values, other: other, date: date)
      return ready if ready[:error]

      file_sogi(ready[:dfn], file: GENDER_IDENTITY_FILE, multiple: GENDER_IDENTITY_VALUE_FILE,
                code_file: GENDER_IDENTITY_CODE_FILE, values: values, other: ready[:other], day: ready[:day])
    end
    shape :set_gender_identity, resource: "registrations", verb: "PUT",
          path: "/patients/{dfn}/registrations/gender-identity"

    # File a sexual-orientation row. SETSO^AUPNSOGI reaches AUPNSOG3, which
    # UPDATE^DIE's #9000001.9301 and #9000001.93011 (.01 pointer to
    # #9999999.103). No #8994 entry reaches SETSO (rpms-rpc#418, resolution
    # 2). Same DDR FILER contract as set_gender_identity, including one
    # mode ADD call when ^AUPNPAT(PAT,93,EDT) already exists.
    # S9394^AUPNSOG3 makes two UPDATE^DIE calls; this gem makes one so a
    # refused add cannot follow a delete. Each distinct value is read on
    # #9999999.103 field 1 before the date rows are listed.
    # $$SO^AUTSOGI(val,"I") returns "" for an unknown record: a genuine
    # [ERROR] reply is :invalid and files nothing. A reply with neither
    # [Data] nor [ERROR] and no field rows (malformed: true) is
    # :lookup_failed, and the message names the file and field. A "[Data]"
    # reply with no field 1 row is :lookup_failed, and nothing is filed.
    # other text that after strip contains "^", a control character, or is
    # exactly "@" is :invalid and sends no RPC. Ordinary text still files.
    # Field 2 is always filed: the text when a chosen value's CODE is OTH
    # and the text is non-blank ($$SO^AUTSOGI(val,"C")), otherwise "".
    # FileMan xrefs ASO1/ASO2 still fire; SETSO's code translation and
    # defaults do not.
    def set_sexual_orientation(dfn, values:, other: nil, date: nil)
      ready = prepare_sogi(dfn, values: values, other: other, date: date)
      return ready if ready[:error]

      file_sogi(ready[:dfn], file: SEXUAL_ORIENTATION_FILE, multiple: SEXUAL_ORIENTATION_VALUE_FILE,
                code_file: SEXUAL_ORIENTATION_CODE_FILE, values: values, other: ready[:other], day: ready[:day])
    end
    shape :set_sexual_orientation, resource: "registrations", verb: "PUT",
          path: "/patients/{dfn}/registrations/sexual-orientation"

    # File a legal-sex history row. SETLSEX^AUPNSOGI reaches AUPNSOG3:53,
    # which UPDATE^DIE's #9000001.9201 (.01 EFFECTIVE DATE dinum, 1 LEGAL SEX,
    # 2 SOURCE pointer to #9000030, 3 DATE ENTERED). The IENS is
    # $S($D(^AUPNPAT(PAT,92,EDT)):EDT,1:"+1"). The date rows are listed with
    # DDR LISTER (iens ",<dfn>,", fields "@;.01I", flags "IP"). A row whose
    # first piece equals the requested FileMan date is mode EDIT at
    # "<fmdate>,<dfn>,". No such row, including an empty [Data], is mode ADD
    # with placeholder 1 DINUM'd to the date. A nil reply, [Errors], or a
    # reply with no [Data] line is :lookup_failed and files nothing.
    # "[Data]" with no rows is a missing date. No #8994 entry reaches SETLSEX
    # (rpms-rpc#418, resolution 2). sex must already be M, F, or X; source
    # must already be the #9000030 IEN. DATE ENTERED is the server's today
    # (ORWU DT), filed by this method: FILEC^DDR3 does not default it to DT.
    # An omitted date is that same day.
    def set_legal_sex(dfn, sex:, source:, date: nil)
      id = patient_dfn(dfn)
      return invalid("a positive DFN is required") unless id
      return invalid("legal sex must be M, F, or X") unless sex.is_a?(String) && LEGAL_SEX_CODES.include?(sex.strip.upcase)
      return invalid("source must be a positive integer") unless positive_integer?(source)

      return invalid("date must be a Date") unless date.nil? || date.instance_of?(Date)

      sex_code = sex.strip.upcase
      today = FilemanDateParser.to_fileman(ServerClock.today)
      day = date ? fileman_day(date) : today
      in_context do
        file_dated_row(LEGAL_SEX_FILE, id, day) do |node|
          [
            { file: LEGAL_SEX_FILE, field: ".01", iens: node, value: day },
            { file: LEGAL_SEX_FILE, field: "1", iens: node, value: sex_code },
            { file: LEGAL_SEX_FILE, field: "2", iens: node, value: source.to_s },
            { file: LEGAL_SEX_FILE, field: "3", iens: node, value: today }
          ]
        end
      end
    end
    shape :set_legal_sex, resource: "registrations", verb: "PUT",
          path: "/patients/{dfn}/registrations/legal-sex"

    # The name the patient goes by (rpms-ux S-REG-12.1): #9000001 9001
    # PREFERRED NAME, read with DDR GETS ENTRY DATA (flags I). $$GETPREF^AUPNSOGI
    # reads the same field, and no #8994 entry reaches it. Returns the stored
    # text, "" when none is on file. A missing #9000001 entry, a nil reply or a
    # malformed one raises Client::RpcError, so a failed read is never shown
    # as "none on file". Sends no RPC for a bad DFN (ArgumentError).
    def preferred_name(dfn)
      id = patient_dfn(dfn)
      raise ArgumentError, "a positive DFN is required" unless id

      read = in_context { read_internal_field(PATIENT_FILE, "#{id},", PREFERRED_NAME_FIELD) }
      raise Client::RpcError, read[:message] if read.is_a?(Hash)

      read
    end
    shape :preferred_name, resource: "registrations", verb: "GET",
          path: "/patients/{dfn}/registrations/preferred-name"

    # File the name the patient goes by (rpms-ux S-REG-12.1), or clear it with
    # a blank name. $$SETPREF^AUPNSOGI (AUPNSOG3.m:6) is the IHS PATIENT API:
    # one FILE^DIE of FDA(9000001,DFN_",",9001), with a blank value sent as
    # "@". AG's roll-and-scroll edits the same field with a plain ^DIE
    # (PREF^AGED14, DR="9001"), so FileMan's input transform is the only check
    # AG makes. No #8994 entry reaches either, and AG's GUI windows have no
    # parameter for 9001 (openrpms#1059), so this is DDR FILER mode EDIT, which
    # is FILE^DIE with no "E" flag, the same call SETPREF makes.
    #
    # What runs: the field's two MUMPS cross-references fire on the write
    # (BPRF, S9001^AUPNSOGX: "FAMILY,PREFERRED" into the PATIENT "B" index, so
    # a patient search by the preferred name finds the patient; APRF). What
    # SETPREF does beyond FILE^DIE is only its return value ($$GETPREF), which
    # this method does not need. The input transform does not run on an
    # internal FILE^DIE, so this method applies it: after strip, 1 to 30
    # characters. Text with "^" or a control character, or exactly "@", is
    # :invalid. Case is kept as typed, as ^DIE keeps it.
    #
    # Rules (rpms-rpc#549): the read and the write run inside Agg.editing (AGG
    # LOCK PATIENT / AGG UNLOCK PATIENT), which returns its own failure hash
    # and sends no DDR call when the lock is not taken. The field is read
    # first (read_internal_field); a failed read files nothing: :lookup_failed,
    # or :not_found when the patient has no #9000001 entry. When the stored
    # name already equals the new one, nothing is filed and the answer is
    # { success: true, changed: false }. Otherwise one DDR FILER EDIT:
    # { success: true, changed: true }, { success: false, error: :filer_failed,
    # message: } with FileMan's refusal, or nil when DDR FILER gives no reply
    # (the outcome is unknown).
    def set_preferred_name(dfn, name)
      id = patient_dfn(dfn)
      return invalid("a positive DFN is required") unless id
      return invalid("the preferred name must be text") unless name.nil? || name.is_a?(String)

      text = name.to_s.strip
      return invalid("the preferred name cannot be @ or contain ^ or a control character") if refused_free_text?(text)
      if text.length > PREFERRED_NAME_MAX
        return invalid("the preferred name must be #{PREFERRED_NAME_MAX} characters or fewer")
      end

      Agg.editing(dfn: id) { in_context { write_preferred_name(id, text) } }
    end
    shape :set_preferred_name, resource: "registrations", verb: "PUT",
          path: "/patients/{dfn}/registrations/preferred-name"

    # File one MBI history row. ADDMBI^AUPNMBI (AUPNMBI.m:6) UPDATE^DIE's
    # #9000001.44 (.01 EFFECTIVE DATE dinum, 1 MBI uppercased, 2 SOURCE,
    # 3 DATE ENTERED, 4 ENTERED BY = DUZ). ADDMBI uses "?+1" when
    # ^AUPNPAT(PAT,44,EFFDATE) exists and "+1" when it does not. This method
    # lists #9000001.44 with DDR LISTER (iens ",<dfn>,", fields "@;.01I",
    # flags "IP"). A row whose first piece equals the effective FileMan date
    # is mode EDIT at "<fmdate>,<dfn>,". No such row, including an empty
    # [Data], is mode ADD with placeholder 1 DINUM'd to the date. A nil
    # reply, [Errors], or a reply with no [Data] line is :lookup_failed
    # and files nothing. "[Data]" with no rows is a missing date.
    # No #8994 entry reaches ADDMBI (rpms-rpc#418, resolution 2), so this is
    # DDR FILER. Field 1's triggers and xrefs still fire. Anything else
    # ADDMBI does is not run. The MBI is uppercased here; DATE ENTERED is the
    # server's today (ORWU DT); ENTERED BY is the signed-on DUZ. ADDMBI^AUPNMBI
    # always sets FDA(SF,IENS,2)=$G(SOURCE) (AUPNMBI.m:19). On an existing
    # row this EDIT call files field 2 as "@" when source is omitted, so a
    # source already stored is cleared, and files the source when one is
    # given. On a new row, source is filed only when given. A missing DUZ,
    # or an MBI that is not 11 letters or digits, sends no RPC.
    def add_mbi(dfn, mbi:, effective_date:, source: nil)
      id = patient_dfn(dfn)
      return invalid("a positive DFN is required") unless id

      canonical = canonical_mbi(mbi)
      return invalid("MBI must be 11 letters or digits") unless canonical

      day = fileman_day(effective_date)
      return invalid("effective date must be a Date") unless day
      return invalid("source must be a positive integer") unless source.nil? || positive_integer?(source)

      duz = signed_on_duz
      return invalid("a signed-on DUZ is required") unless duz

      today = FilemanDateParser.to_fileman(ServerClock.today)
      in_context do
        file_dated_row(MBI_FILE, id, day) do |node, adding|
          rows = [
            { file: MBI_FILE, field: ".01", iens: node, value: day },
            { file: MBI_FILE, field: "1", iens: node, value: canonical }
          ]
          filed_source = mbi_source_value(source, adding: adding)
          rows << { file: MBI_FILE, field: "2", iens: node, value: filed_source } unless filed_source.nil?
          rows << { file: MBI_FILE, field: "3", iens: node, value: today }
          rows << { file: MBI_FILE, field: "4", iens: node, value: duz }
          rows
        end
      end
    end
    shape :add_mbi, resource: "registrations", verb: "POST", path: "/patients/{dfn}/registrations/mbi"

    # MBI history for one patient. GETMBI/HISTMBI^AUPNMBI have no RPC that
    # returns the MBI (GETMBI is reached only inside lab-manifest RPCs), so
    # this reads #9000001.44 with DDR LISTER (LISTC^DDR). #9000001 is DINUM'd
    # to the DFN. DDR GETS ENTRY DATA of #9000001 .01 (flags I) runs first:
    # a nil reply, an error reply, or a [Data] reply that omits the .01 row
    # raises Client::RpcError and the subfile is not listed. A failed list
    # (no reply, [Errors], or a reply with no [Data] line) raises
    # Client::RpcError. "[Data]" with no rows is []. Field 1 MBI is required
    # in the DD; a row whose MBI is blank raises Client::RpcError rather than
    # returning mbi: "". An empty subfile is [].
    #
    # Returns [{ effective_date: Date, mbi:, source: Integer or nil }].
    def mbis(dfn)
      id = patient_dfn(dfn)
      raise ArgumentError, "a positive DFN is required" unless id

      listed = in_context do
        require_ihs_patient!(id)
        DdrFileman.lister(file: MBI_FILE, iens: ",#{id},", fields: ".01I;1;2I", flags: "IP")
      end
      raise Client::RpcError, "DDR LISTER gave no reply for #9000001.44" if listed.nil?
      raise Client::RpcError, "DDR LISTER refused #9000001.44" if listed[:error]

      listed[:entries].map { |entry| mbi_row(entry) }
    end
    shape :mbis, resource: "registrations", verb: "GET", path: "/patients/{dfn}/registrations/mbis"

    # File #2 .02 SEX and the eligibility cascade SEXELIG^AGUTL performs.
    # SEXELIG^AGUTL (AGUTL.m:51) is the BPRM AG_SetPatientGenderQ target. It
    # reads #2 .02 internal and UPDATE^DIE's #9000003.11 .08 GENDER (each
    # sub-entry of every #9000003 entry on ^AUPNMCR("B",DFN) whose .01 is
    # the DFN), #9000004 .07 SEX OF INSURED (^AUPNMCD("B",DFN)), and
    # #9000005.11 .08 GENDER (^AUPNRRE("B",DFN)). That cascade is not a
    # cross-reference, so a #2 .02 write alone does not run it. No #8994
    # entry reaches SEXELIG (callers are AG2A, roll-and-scroll, and the
    # AG71A11 KIDS post-install), so this is DDR FILER (rpms-rpc#418,
    # resolution 2).
    #
    # AG2A.m:58-64 files #2 .02 interactively first and, when that sex
    # changed, deletes #9000001 .23 SSN VERIFICATION STATUS, then calls
    # SEXELIG^AGUTL. This method deliberately uses a different order. It
    # deletes .23 first, then files #2 .02, then the eligibility cascade,
    # each a DDR FILER mode EDIT (FILE^DIE). The end state on success is
    # the same as AG2A's. Filing .02 first left a failed .23 delete
    # unrepairable: the retry pre-reads the new sex and skips the delete,
    # so SSN VERIFICATION STATUS stays set for a sex that changed. With
    # .23 first, a half-done run leaves .23 cleared and .02 unchanged. A
    # retry sees the stored sex differ from the code and .23 blank, skips
    # the delete, files .02, runs the cascade, and finishes.
    # #2 .02 is the set M/F/U. Its traditional xrefs and trigger (ASX,
    # AENR02, IVM02, AVAFC02, ADGRU02, the trigger to .083 CHECK FOR
    # DUPLICATE, AAVABDW2) are FileMan and fire on that EDIT. Mode EDIT on
    # #2 .02 was verified live. sex is stripped and upcased. MALE/FEMALE
    # are not translated. A bad DFN or sex sends no RPC.
    #
    # Every DDR read and write runs inside Agg.editing(dfn: id), the lock
    # Registration.update takes (AGG LOCK PATIENT, then AGG UNLOCK PATIENT,
    # under AGGRPC). A lock that is not taken returns Agg's failure hash
    # and sends no DDR call: :lock_failed when the lock is held elsewhere
    # (the message names who) or gives no reply, and :invalid_dfn when the
    # result is -1. Unlock is not sent unless the lock was taken. When it
    # was, unlock always follows, including when a later read or write
    # fails. The DDR calls inside the lock bind CIAV VUECENTRIC.
    #
    # Reads, before any write: #2 .02 and #9000001 .23 (DDR GETS ENTRY
    # DATA, flags I). A nil reply, a [Data] reply that omits the field
    # row, or a reply with neither [Data] nor [ERROR] and no field rows
    # is :lookup_failed. The nil and malformed messages name the file and
    # the field. A genuine [ERROR] reply is :not_found. An empty field
    # still comes back as a row. Then the B xref of #9000003, #9000004, and
    # #9000005 (fields @;.01I, flags IP, from one below the DFN, max 100).
    # A row whose .01 is not this DFN is ignored. #9000003 and #9000005
    # list subfile .11 (iens ",<ien>,"). A nil reply, [Errors], or a reply
    # with no [Data] line is :lookup_failed. "[Data]" with no rows is an
    # empty list. A MORE line on a subfile is :lookup_failed: the flat
    # DDR parameter cannot carry FROM("IEN"). A MORE line on the B list is
    # :lookup_failed unless the last row's .01 is already past this DFN.
    # A failed lookup files nothing.
    #
    # Writes, in order, each its own EDIT. #9000001 .23 is set to "@" only
    # when clear_ssn_verification? is true (the pre-read says .02 changes
    # and .23 is non-blank). #2 .02 is always filed, whether or not it
    # changed. Then one EDIT of every eligibility row, when any were
    # found. A retry after :partial finishes the job. When .23 was cleared
    # and .02 was not filed, the retry sees the stored sex differ and .23
    # blank, skips the delete, files .02, and runs the cascade. A :partial
    # on the cascade is retried by repeating the call: the cascade always
    # runs when rows exist and the earlier EDITs on that call succeeded.
    # The writes are not atomic. A refusal of the first call, or a reply
    # with no [Data], is :filer_failed and later calls are not sent. nil
    # only when the first FILER call gives no reply. A reply with no
    # [Data] is not a no-reply: filer success is false, so the first call
    # is :filer_failed and a later call is :partial with the refusal
    # wording. A refusal, a reply with no [Data], or no reply on a later
    # call is :partial. When .02 fails after the .23 delete, the message
    # names #2 .02 and says it was not filed (refusal or no [Data]), or,
    # on no reply, that the outcome of the last write is unknown and that
    # #2 .02 may not have been filed. Both say #9000001 .23 was already
    # cleared. A cascade failure names eligibility, on a refusal and on no
    # reply. Success is { success: true }.
    #
    # What this path skips: anything AG2A does interactively beyond the
    # .23 delete and SEXELIG (prompts, confirmation). SEXELIG^AGUTL is not
    # called by name. update(dfn, sex:) still goes through AGG UPDATE
    # PATIENT, which files #2 .02 and does not call SEXELIG^AGUTL.
    def set_sex(dfn, sex)
      id = patient_dfn(dfn)
      return invalid("a positive DFN is required") unless id

      code = canonical_patient_sex(sex)
      return invalid("sex must be M, F, or U") unless code

      Agg.editing(dfn: id) { in_context { write_patient_sex(id, code) } }
    end
    shape :set_sex, resource: "registrations", verb: "PUT", path: "/patients/{dfn}/registrations/sex"

    # Not supported. ^AUPNICP (#9000035) is written by LOADICP/DELICP^AGCAT
    # and REVERSE^AGED4A2 with DIC/DIK sequencing. No #8994 entry reaches
    # that writer. Sends no RPC.
    def set_insurance_billing_order(_dfn, _order)
      not_supported("Insurance billing order is not supported. ^AUPNICP is written by " \
                    "LOADICP/DELICP^AGCAT with sequencing no RPC performs.")
    end

    # Not supported. USED^AGUTILS scans 3PB bills and claims. It is only an
    # internal guard inside AGG UPDATE MEDICAID; no RPC returns it. Sends no RPC.
    def insurance_in_use(_dfn)
      not_supported("Insurance in use is not supported. USED^AGUTILS scans 3PB bills and " \
                    "claims, and no RPC returns it.")
    end

    # What AG's Personal Detail and Address windows show for a patient, read
    # the way AG's client reads them before an edit: AGG BUILD WINDOW DISPLAY
    # (BLD^AGGWDISP), once per window. Values are AG's: pointers and choices
    # as { internal:, external: } (internal is the IEN or the code), dob as a
    # Date (dob_text keeps AG's text, which may be imprecise), the rest text.
    # The SSN is returned as filed: a caller that shows it applies AGZVIEWSSN.
    # Email is not in AG's display (Patient.contact reads it).
    #
    # Returns the record, or nil when either read gets no reply, or the
    # patient has no name (no such patient).
    def record(dfn)
      dfn = dfn.to_i
      return nil unless dfn.positive?

      personal = Agg.window_values(window: WINDOW_PERSONAL_DETAIL, dfn: dfn)
      address = personal && Agg.window_values(window: WINDOW_ADDRESS, dfn: dfn)
      return nil if address.nil? || personal["PTNAME"].to_s.strip.empty?

      record_from(dfn, personal, address)
    end
    shape :record, resource: "registrations", verb: "POST", path: "/patients/{dfn}/registrations"

    # The files the pointer attributes of an update point at (#2 and #9000001
    # DD; the windows' node 2 piece 3 names the same files: 11, 13, 5 and
    # 9999999.75).
    PICK_LIST_FILES = {
      marital_status: "11", religion: "13", birth_state: "5", state: "5", employer: "9999999.75"
    }.freeze

    # The entries a pointer attribute can take, for a clerk to choose from:
    # LIST^DIC over the file's "B" index (DDR LISTER), as RpmsRpc::Tribal
    # lists tribes and communities. part: narrows to names starting with the
    # text. Returns [{ ien:, name: }], [] when FileMan answers with an error,
    # or nil when the broker gives no reply.
    def pick_list(attribute, part: nil)
      require_relative "ddr_fileman"
      file = PICK_LIST_FILES.fetch(attribute) { raise ArgumentError, "no pick list for #{attribute}:" }
      listing = DdrFileman.lister(file: file, fields: "@;.01", part: part, xref: "B", max: "200")
      return nil if listing.nil?
      return [] if listing[:error]

      listing[:entries].map { |entry| { ien: entry[:ien].to_i, name: entry[:pieces]&.first } }
    end
    shape :pick_list, resource: "registrations", verb: "GET", path: "/registrations/pick-list"

    # AG's display parameter for each attribute record returns.
    RECORD_PARAMETERS = {
      name: "PTNAME", name_last: "AGGPTLNM", name_first: "AGGPTFNM", name_middle: "AGGPTMNM",
      name_suffix: "AGGPTSFX", ssn: "AGGPTSSN", ssn_verification: "AGGPTSSV", sex: "AGGPTSEX",
      marital_status: "AGGPTMAR", hrn: "AGGPTHRN", birth_city: "AGGPTPBC", birth_state: "AGGPTPBS",
      employer: "AGGPTEPL", employment_status: "AGGEMSTS", religion: "AGGPTRLG"
    }.freeze

    ADDRESS_PARAMETERS = {
      address_line1: "AGGPTAD1", address_line2: "AGGPTAD2", address_line3: "AGGPTAD3", city: "AGGPTCTY",
      state: "AGGPTSTE", zip: "AGGPTZIP", phone_home: "AGGPTHPH", phone_work: "AGGPTWPH",
      phone_other: "AGGPTOPH", community: "AGGPTCOM"
    }.freeze

    # The values AG's update windows check before they save, by parameter: the
    # check's window and the companions it names (#9009068.3 entries 1 and 2,
    # field node 2). SSN^AGGWVAL takes the DFN: a number already on ANOTHER
    # patient is refused, and one the SSA has verified cannot be edited.
    # DOB^AGGWVAL refuses a date before 1871 or in the future, ZIP^AGGWVAL a
    # zip that is not 5 or 9 digits. Reason for No SSN is not offered on update.
    #
    # The name is the exception. Personal Detail files PTNAME (#2 .01) with
    # FILE^DIE and no "E" flag (AGGPTUPD.m:124), so FileMan does not run the
    # field's input transform, and the window defines no server check for it:
    # AG's client builds the name from its pieces (FORM^AGGWTRIG). A name not
    # in LAST,FIRST form would be filed as typed (live, 2026-11-03). AG's
    # check of a patient name is NAM^AGGWVAL ($$FORMAT^DPTNAME, 3 to 35
    # characters, a comma and no space after it), which the Aliases window
    # (#9009068.3 entry 33) runs on AGGPTALS, the patient's other names; the
    # name is checked there.
    WINDOW_ALIASES = "Aliases"

    # parameter => [window whose check runs, the parameter it is asked about]
    UPDATE_VALIDATIONS = {
      "PTNAME" => [ WINDOW_ALIASES, "AGGPTALS" ],
      "AGGPTSSN" => [ WINDOW_PERSONAL_DETAIL, "AGGPTSSN" ],
      "AGGPTDOB" => [ WINDOW_PERSONAL_DETAIL, "AGGPTDOB" ],
      "AGGPTZIP" => [ WINDOW_ADDRESS, "AGGPTZIP" ]
    }.freeze

    private

    # Files the HRN for a patient just created, and returns it, or the
    # :hrn_file_failed result (with the DFN: the patient exists).
    #
    #   :derive     HRN := DFN. FileMan's IEN allocation already assigned a
    #               unique DFN; echo it into the HRN field via the delegation
    #               update path. No client-side uniqueness: unique by
    #               construction (#214).
    #   :temporary  AG's next temporary number (Agg.temporary_hrn, the
    #               mini-registration's T-number), filed the same way.
    def file_hrn(dfn, source)
      hrn = source == :temporary ? Agg.temporary_hrn(dfn: dfn) : dfn.to_s
      unless hrn
        return hrn_file_failed(dfn, "AGG GET TEMP PAT HRN gave no number")
      end
      if source == :derive
        refused = derived_hrn_refusal(dfn, hrn)
        return refused if refused
      end

      updated = Agg.update_patient(window: AGG_WINDOW, dfn: dfn, params: { "AGGPTHRN" => hrn })
      return hrn if updated && updated[:success]

      hrn_file_failed(dfn, updated&.dig(:message).to_s)
    end

    # DDR LISTER of #9000001.41 under CIAV VUECENTRIC, after AG has reported
    # the HRN write. Fields are "@;.02" (suppress .01, so piece 0 is .02
    # under every DDR version). nil when some entry's .02 equals the HRN
    # just filed. An empty multiple or a different number fails closed.
    # A nil reply, an error reply, RpcError, ConnectionError (TimeoutError
    # is a subclass), or ParseError returns hrn_file_failed(dfn,
    # HRN_UNREADABLE). AG has already created the chart, so the caller gets
    # the DFN back instead of an exception. The rescue wraps this read-back
    # only. The message is fixed text: it names no HRN, name, DOB, or SSN.
    def confirm_hrn_filed(dfn, hrn)
      listing = read_hrn_multiple(dfn)
      return hrn_file_failed(dfn, HRN_UNREADABLE) if listing.nil? || listing[:error]
      return if hrn_multiple_includes?(listing, hrn)

      hrn_file_failed(dfn, HRN_NOT_ON_MULTIPLE)
    rescue Client::RpcError, Client::ConnectionError, Client::ParseError
      hrn_file_failed(dfn, HRN_UNREADABLE)
    end

    def read_hrn_multiple(dfn)
      in_context do
        DdrFileman.lister(file: HEALTH_RECORD_MULTIPLE, iens: ",#{dfn},", fields: "@;.02", flags: "IP")
      end
    end

    def hrn_multiple_includes?(listing, hrn)
      Array(listing[:entries]).any? { |entry| entry[:pieces]&.[](0) == hrn }
    end

    # AG files the HRN with .02/// (AGGPTUPD.m:104), past the field's input
    # transform, so HRN^AGGWVAL (AGGWVAL.m:101-110) never sees a derived
    # number. Ask it first, as the given-HRN path does, with the new DFN: a
    # number another patient holds at this facility is not filed (#610). No
    # answer fails closed. Either way the chart exists without an HRN, and
    # the message names no number or patient.
    def derived_hrn_refusal(dfn, hrn)
      checked = check_field({ "AGGPTHRN" => hrn.to_s, "DFN" => dfn.to_s })
      unless checked
        return hrn_file_failed(dfn, "RPMS could not check the derived HRN (AGG WINDOW DATA VALIDATION " \
                                    "gave no answer); no HRN was filed")
      end
      return if checked[:valid]

      { success: false, error: :hrn_already_assigned, dfn: dfn,
        message: "the derived HRN is already assigned to another patient at this facility; no HRN was filed" }
    end

    def hrn_file_failed(dfn, message)
      { success: false, error: :hrn_file_failed, dfn: dfn, message: message }
    end

    # Where this registration's HRN comes from: attrs[:hrn_source] (:derive,
    # :temporary, or :given with hrn:), else the module's hrn_mode: derive,
    # or in clerk mode the hrn: given (:none when there is none, as before).
    def hrn_source(attrs)
      source = attrs[:hrn_source]
      if source.nil?
        return :derive unless hrn_mode == HRN_MODE_CLERK

        return present?(attrs[:hrn]) ? :given : :none
      end
      raise ArgumentError, "hrn_source must be :derive, :temporary or :given" unless %i[derive temporary given].include?(source)
      raise ArgumentError, "hrn_source: :given needs hrn:" if source == :given && !present?(attrs[:hrn])

      source
    end

    def validate_identity(params)
      date = identity_date(params["AGGPTDOB"])
      fields = []
      fields << :last_name unless present?(params["AGGPTLNM"])
      fields << :first_name unless present?(params["AGGPTFNM"])
      fields << :dob unless date
      fields << :sex unless %w[MALE FEMALE].include?(params["AGGPTSEX"])
      unless fields.empty?
        return { success: false, error: :identity_unverifiable,
                 message: "patient identity missing or invalid: #{fields.join(', ')}" }
      end

      # Use the same unambiguous date in the lookup and the subsequent add.
      params["AGGPTDOB"] = date.strftime("%m/%d/%Y")
      nil
    end

    def identity_date(value)
      text = value.to_s.strip
      case text
      when %r{\A\d{1,2}/\d{1,2}/\d{4}\z} then Date.strptime(text, "%m/%d/%Y")
      when %r{\A\d{1,2}/\d{1,2}/\d{2}\z} then Date.strptime(text, "%m/%d/%y")
      when /\A\d{4}-\d{2}-\d{2}\z/ then Date.iso8601(text)
      when /\A\d{7}\z/ then FilemanDateParser.parse_date(text)
      else FilemanDateParser.parse_external_date(text)
      end
    rescue ArgumentError
      nil
    end

    def duplicate_identity(params, allow_duplicate:, reviewed_dfns: nil, lookup_client: RpmsRpc.client)
      candidates = RpmsRpc.with_client(lookup_client) { Agg.registration_candidates(params) }
      return identity_unverifiable unless candidates
      return if candidates.empty?

      candidate_dfns = candidates.map { |candidate| candidate[:dfn] }.uniq.sort
      if reviewed_dfns.nil?
        return if allow_duplicate == true
      elsif (candidate_dfns.map(&:to_s) - Array(reviewed_dfns).map(&:to_s)).empty?
        # Every candidate this lookup found was reviewed (#494).
        return
      end

      { success: false, error: :duplicate_identity,
        candidate_dfns: candidate_dfns,
        message: "matching patient candidates require explicit override" }
    rescue Client::RpcError, Client::ConnectionError
      identity_unverifiable
    end

    def identity_unverifiable(message = "patient duplicate lookup could not be verified")
      { success: false, error: :identity_unverifiable, message: message }
    end

    LOOKUP_NEEDS_BMX = "patient duplicate lookup cannot be verified over CIA: scope a BmxClient signed on " \
                       "as the same user with Registration.with_lookup_client (rpms-rpc#609)"
    LOOKUP_OTHER_USER = "patient duplicate lookup client is not signed on as the same user and division"

    # The client the duplicate lookup runs on (see register): the scoped
    # BmxClient, RpmsRpc.client when it is not a CiaClient, :cia_only when it
    # is and none is scoped, :other_user when the two sessions do not show the
    # same user: DUZ, bound division and the user's division list. A DUZ is
    # local to its database, so the division facts are compared too; two
    # copies of one database still look alike, which is the host's to avoid.
    def duplicate_lookup_client(lookup_client)
      session = RpmsRpc.client
      if lookup_client.nil?
        return defined?(RpmsRpc::CiaClient) && session.is_a?(RpmsRpc::CiaClient) ? :cia_only : session
      end
      return :other_user unless same_user?(session, lookup_client)

      lookup_client
    end

    def same_user?(session, lookup)
      return false unless session.respond_to?(:duz) && !session.duz.to_s.empty?
      return false unless lookup.duz.to_s == session.duz.to_s

      return true unless session.respond_to?(:division) && session.respond_to?(:divisions)

      division_key(session.division) == division_key(lookup.division) &&
        Array(session.divisions).map { |d| division_key(d) }.sort == Array(lookup.divisions).map { |d| division_key(d) }.sort
    end

    # A division as both brokers report it: CIA's DIVGET and BMX's XUS
    # DIVISION GET carry the IEN and station; the name and default flag vary.
    def division_key(division)
      division.is_a?(Hash) ? [ division[:ien].to_i, division[:station].to_s ] : nil
    end

    # The name as LAST^FIRST^MIDDLE^SUFFIX, which name_parts splits into
    # AG's AGGPTLNM/FNM/MNM/SFX. A "LAST,REST" string is split at the first
    # comma, with REST riding the FIRST piece.
    def name_pieces(attrs)
      pieces =
        if attrs[:name_last]
          [ attrs[:name_last], attrs[:name_first], attrs[:name_middle], attrs[:name_suffix] ]
            .map { |p| p.to_s.strip.upcase }
        else
          name = attrs[:name].to_s.strip.upcase
          raise ArgumentError, "registration name is required" if name.empty?
          last, rest = name.split(",", 2)
          [ last.to_s.strip, rest.to_s.strip ]
        end
      if pieces.any? { |p| p.include?("^") }
        raise ArgumentError, "registration name must not contain '^'"
      end
      pieces.join("^").sub(/\^+\z/, "")
    end

    # AG window values are FileMan-external, so dates go over as MM/DD/YYYY.
    def external_date(value)
      return value.strftime("%m/%d/%Y") if value.is_a?(Date) || value.is_a?(Time)
      value.to_s
    end

    # One AGG UPDATE PATIENT call per window, in order; stop at the first
    # window that is not filed or not answered, and name the windows filed
    # before it.
    def update_windows(dfn, params_by_window)
      filed = []
      params_by_window.each do |window, params|
        result = Agg.update_patient(window: window, dfn: dfn, params: params)
        return nil if result.nil?
        unless result[:success]
          return { success: false, error: result[:error], window: window,
                   message: result[:message].to_s, filed_windows: filed }
        end

        filed << window
      end
      { success: true, dfn: dfn, events_not_sent: [ :registration_log_stamp ] }
    end

    # { window => { PARAMETER => value } } for the attributes given, after
    # refusing anything AG's update windows do not file.
    def update_params(attrs)
      refuse_unoffered(attrs)
      given = attrs.reject { |_, value| value.nil? }
      check_community(given)

      by_window = {}
      given.each do |name, value|
        attribute = UPDATE_ATTRIBUTES.fetch(name)
        (by_window[attribute.window] ||= {})[attribute.parameter] = update_value(attribute, value, given)
      end
      move_date_moved_last(by_window)
    end

    def refuse_unoffered(attrs)
      legacy = attrs.slice(:patient_fields, :ihs_fields)
      raise AttributeNotOfferedError, legacy_migration_message(legacy) unless legacy.empty?

      attrs.each_key do |name|
        raise AttributeNotOfferedError, "#{name}: is not offered: #{NOT_OFFERED[name]}" if NOT_OFFERED.key?(name)
        raise ArgumentError, "unknown patient attribute #{name}:" unless UPDATE_ATTRIBUTES.key?(name)
      end
    end

    # The message for a caller still sending field numbers: each field's
    # attribute, or why there is none.
    def legacy_migration_message(legacy)
      files = { patient_fields: "2", ihs_fields: PATIENT_FILE }
      lines = legacy.flat_map do |key, fields|
        Hash(fields).keys.map do |field|
          file = files.fetch(key)
          name = UPDATE_ATTRIBUTES.find { |_, a| a.file == file && a.field == field.to_s }&.first
          why = FIELD_NOT_OFFERED[[ file, field.to_s ]] || "not in AG's update windows"
          "##{file} #{field}: #{name ? "use #{name}:" : "not offered (#{why})"}"
        end
      end
      "patient_fields:/ihs_fields: were removed; Patient.update takes named attributes " \
        "that AG files (rpms-rpc#381). #{lines.join('; ')}"
    end

    def check_community(given)
      if given.key?(:community_ien) != given.key?(:community_since)
        raise ArgumentError, "community_ien and community_since go together " \
                             "(AG files the community with the date moved)"
      end
      # UPD reads ^AUTTCOM(AGGPTCOM,0) with no $G (AGGPTUPD.m:93), so a
      # cleared community would be an M error, not a cleared field.
      return unless given.key?(:community_ien) && given[:community_ien].to_s.strip.empty?

      raise ArgumentError, "community_ien cannot be cleared through AG"
    end

    # AGGPTCDT goes last in its window: UPD re-converts it with
    # $$DATE^AGGUL1 at the top of every later parameter's turn
    # (AGGPTUPD.m:61), while COMM^AGGPTADD converts an external date itself
    # (AGGPTADD.m:151). Sent last, it is converted exactly once.
    def move_date_moved_last(by_window)
      params = by_window[WINDOW_ADDRESS]
      date_moved = UPDATE_ATTRIBUTES[:community_since].parameter
      params[date_moved] = params.delete(date_moved) if params&.key?(date_moved)
      by_window
    end

    # The value in the form AG's window type takes (see UPDATE_ATTRIBUTES).
    def update_value(attribute, value, given)
      if value.to_s.strip.empty? && UNCLEARABLE.include?(attribute)
        raise ArgumentError, "#{attribute.parameter} cannot be cleared"
      end
      return "" if value.to_s.strip.empty? && attribute.form != :date_moved

      case attribute.form
      when :date then external_date(value)
      when :date_moved then agg_date_moved(community_since: value, dob: given[:dob])
      when :sex then agg_sex(value)
      when :ssn then value.to_s.delete("-")
      when :name then name_value(value)
      when :choice then value.to_s.strip.upcase
      when :pointer then pointer_value(attribute, value)
      else value.to_s
      end
    end

    # PTNAME files #2 .01 as given (type X, FILE^DIE external), so FileMan's
    # own input transform judges the form. Only the wire's "^" is refused here.
    def name_value(value)
      name = value.to_s.strip.upcase
      raise ArgumentError, "name must not contain '^'" if name.include?("^")

      name
    end

    # T parameters file internal (AGGPTUPD.m:82-85,125), so the value must
    # be an IEN.
    def pointer_value(attribute, value)
      ien = value.to_s.strip
      return ien if ien.match?(/\A\d+\z/)

      raise ArgumentError, "#{attribute.parameter} takes the pointed-to IEN (digits only)"
    end

    # The New Patient window fields AG's client checks before it saves, each with
    # the companions its validation names (#9009068.3 entry 28, field node 2:
    # SSN and Reason for No SSN check each other; DOB stands alone). AG's ADD
    # files without these checks: a duplicate SSN files (live, 2026-10-29).
    FIELD_VALIDATIONS = {
      "AGGPTSSN" => %w[AGGNOSSN],
      "AGGNOSSN" => %w[AGGPTSSN],
      "AGGPTDOB" => [],
      # HRN^AGGWVAL: refused when another patient holds the number at the
      # signed-on facility. Checked only when an HRN is sent: an empty one
      # would $ORDER from the start of the "D" index (AGGWVAL.m:103).
      "AGGPTHRN" => []
    }.freeze

    # Runs AG's own check of each field, as its client does, and stops at the
    # first refusal. A check RPMS gives no answer to fails closed: nothing is
    # filed on a field nobody checked (openrpms#1040).
    def validate_fields(params)
      FIELD_VALIDATIONS.each do |field, companions|
        return ssn_or_reason_required if field == "AGGNOSSN" && neither_ssn_nor_reason?(params)
        next if field == "AGGPTHRN" && params[field].to_s.empty?

        values = ([ field ] + companions).to_h { |name| [ name, params[name].to_s ] }.merge("DFN" => "")
        checked = check_field(values)
        unless checked
          return { success: false, error: :validation_unavailable, field: field,
                   message: "RPMS could not check #{field} (AGG WINDOW DATA VALIDATION gave no answer)" }
        end
        return { success: false, error: :agg_invalid, field: field, message: checked[:message] } unless checked[:valid]
      end
      nil
    end

    # AG's check of each value an update sends that AG checks
    # (UPDATE_VALIDATIONS), with the patient's DFN. Stops at the first
    # refusal; fails closed when a check gets no answer.
    def validate_update(dfn, params_by_window)
      params_by_window.each_value do |params|
        params.each do |parameter, value|
          check_window, checked_as = UPDATE_VALIDATIONS[parameter]
          next unless check_window

          checked = check_field({ checked_as => value, "DFN" => dfn.to_s }, window: check_window)
          attribute = UPDATE_ATTRIBUTES.find { |_, a| a.parameter == parameter }.first
          unless checked
            return { success: false, error: :validation_unavailable, field: attribute,
                     message: "RPMS could not check #{parameter} (AGG WINDOW DATA VALIDATION gave no answer)" }
          end
          return { success: false, error: :agg_invalid, field: attribute, message: checked[:message] } unless checked[:valid]
        end
      end
      nil
    end

    def record_from(dfn, personal, address)
      values = RECORD_PARAMETERS.transform_values { |p| record_value(personal[p]) }
                                .merge(ADDRESS_PARAMETERS.transform_values { |p| record_value(address[p]) })
      dob_text = record_value(personal["AGGPTDOB"])
      { dfn: dfn, dob: FilemanDateParser.parse_external_date(dob_text), dob_text: dob_text }.merge(values)
    end

    # Text is stripped, empty is nil; a pair with neither half is nil.
    def record_value(value)
      return (value.values.any? ? value : nil) if value.is_a?(Hash)

      text = value.to_s.strip
      text.empty? ? nil : text
    end

    # With neither an SSN nor a reason, NOSSN^AGGWVAL calls $$ISREQ^AGGUL2, which
    # quits without a value on a site that does not list SSN as required: an M
    # error, after which the broker job hangs on its next AG call (openrpms#1040).
    # That one check is not sent; the registration is refused in AG's own words.
    # Drop this when the build carries the ISREQ fix and AG can answer.
    def neither_ssn_nor_reason?(params)
      params["AGGPTSSN"].to_s.empty? && params["AGGNOSSN"].to_s.empty?
    end

    def ssn_or_reason_required
      { success: false, error: :ssn_or_reason_required, field: "AGGNOSSN", message: "Enter a SSN or a Reason for No SSN" }
    end

    # A broker error on a check is "could not check" (nil), never a pass, and its
    # message is not passed on: it can carry the patient's details.
    # A check RPMS gives no answer to (a broker error, a lost connection) is nil,
    # and the caller fails closed. A refusal is an answer: the user may not run
    # the check (no AGGRPC), so it is raised as the refusal it is (rpms-rpc#702).
    def check_field(values, window: AGG_ADD_WINDOW)
      Agg.validate_field(window: window, params: values)
    rescue Client::RpcRefusedError
      raise
    rescue Client::RpcError, Client::ConnectionError
      nil
    end

    # PARMS for AGG ADD NEW PATIENT (the "New Patient" window).
    # Values are FileMan-external — AGGPTSEX is the coded set value
    # ("MALE"/"FEMALE"), dates MM/DD/YYYY. Absent attributes are omitted
    # (Agg.encode_parms drops nils). HRN is handled by the caller per mode.
    def agg_add_params(attrs)
      last, first, middle, suffix = name_parts(attrs)
      {
        "AGGPTLNM" => last,
        "AGGPTFNM" => first,
        "AGGPTMNM" => blank_to_nil(middle),
        "AGGPTSFX" => blank_to_nil(suffix),
        "AGGPTDOB" => blank_to_nil(external_date(attrs[:dob])),
        "AGGPTSEX" => agg_sex(attrs[:sex]),
        "AGGPTSSN" => blank_to_nil(attrs[:ssn].to_s.delete("-")),
        "AGGNOSSN" => blank_to_nil(attrs[:no_ssn_reason])
      }.merge(agg_ihs_params(attrs))
    end

    # The IHS PATIENT values the "New Patient" window carries (Agg module
    # doc). Pointers are IENs and eligibility is the set code or its name: AG
    # files them internal. Community is the pointer and the date moved
    # together, as AG's window requires of both.
    def agg_ihs_params(attrs)
      community = present?(attrs[:community_ien])
      since = present?(attrs[:community_since])
      if community != since
        raise ArgumentError, "community_ien and community_since go together " \
                             "(AG files the community with the date moved)"
      end

      {
        "AGGPTCLB" => blank_to_nil(attrs[:classification]),
        "AGGPTELG" => blank_to_nil(attrs[:eligibility_status]),
        "AGGPTTRI" => blank_to_nil(attrs[:tribe]),
        "AGGPTCOM" => blank_to_nil(attrs[:community_ien]),
        "AGGPTCDT" => (since ? agg_date_moved(attrs) : nil)
      }
    end

    # AGGPTCDT, the date moved. AG's window offers "B" for at birth, but its
    # GUI turns that into a date before it sends: sent as "B",
    # COMM^AGGPTADD files no #9000001.51 entry and the create still answers
    # success (live, 2026-10-02). So :birth (or "B") becomes the date of
    # birth here, and anything that is not a date is refused rather than
    # sent to be dropped.
    def agg_date_moved(attrs)
      since = attrs[:community_since]
      since = attrs[:dob] if since == :birth || since.to_s.strip.casecmp?("B")
      raise ArgumentError, "community_since: :birth needs dob:" unless present?(since)

      date = external_date(since)
      return date if date.match?(%r{\A\d{1,2}/\d{1,2}/\d{4}\z})

      raise ArgumentError, "community_since must be a Date, MM/DD/YYYY or :birth"
    end

    # What the caller gave that AG's window has no parameter for, by attr key.
    def agg_unsent(attrs)
      unsent = []
      unsent << :community if present?(attrs[:community])
      unsent << :extra_fields unless Array(attrs[:extra_fields]).empty?
      unsent
    end

    # The module doc's events a successful register did not send (#419). A
    # derived or temporary HRN is filed with AGG UPDATE PATIENT, whose
    # EDIT^AGGEXPRT runs AG^AGHL7 and fires the REGISTER event the create
    # staged. A given HRN rides the create, and no HRN sends no update, so
    # that event stays staged.
    def register_events_not_sent(source)
      return [ :mpi_message ] if %i[derive temporary].include?(source)

      [ :mpi_message, :registered_hl7_event ]
    end

    # A successful result names what was not filed; failures pass through.
    def with_unfiled(result, unsent)
      return result unless result.is_a?(Hash) && result[:success] && !unsent.empty?

      result.merge(unfiled: unsent)
    end

    # AGG name pieces as [last, first, middle, suffix] — same "^"-splitting
    # contract as name_pieces (raises on a "^" in any piece / a blank name).
    def name_parts(attrs)
      pieces = name_pieces(attrs).split("^", -1)
      [ pieces[0].to_s, pieces[1].to_s, pieces[2].to_s, pieces[3].to_s ]
    end

    # AGGPTSEX is the C-type window param coded MALE^M / FEMALE^F — the
    # client sends the external set value. Map "M"/"F" to it; pass any other
    # value through uppercased.
    def agg_sex(sex)
      case sex.to_s.strip.upcase
      when "M", "MALE" then "MALE"
      when "F", "FEMALE" then "FEMALE"
      else blank_to_nil(sex.to_s.strip.upcase)
      end
    end

    def blank_to_nil(value)
      s = value.to_s
      s.empty? ? nil : s
    end

    def present?(value)
      !value.nil? && !value.to_s.strip.empty?
    end

    # "^", a control character, or a value that is exactly "@" after strip.
    # Blank and nil are not this refusal.
    def refused_free_text?(text)
      text.include?("^") || text.match?(/[[:cntrl:]]/) || text == "@"
    end

    def prepare_sogi(dfn, values:, other:, date:)
      id = patient_dfn(dfn)
      return invalid("a positive DFN is required") unless id
      return invalid("values must be a non-empty list of positive integers") unless positive_integers?(values)
      return invalid("other must be text") unless other.nil? || other.is_a?(String)

      text = other&.strip
      text = nil if text.nil? || text.empty?
      # "^" breaks a FileMan piece, "@" deletes the field, and a control
      # character is not free text. Blank stays "no other text".
      return invalid("other cannot contain ^, a control character, or be @") if text && refused_free_text?(text)

      return invalid("date must be a Date") unless date.nil? || date.instance_of?(Date)

      { dfn: id, other: text, day: FilemanDateParser.to_fileman(date || ServerClock.today) }
    end

    def file_sogi(dfn, file:, multiple:, code_file:, values:, other:, day:)
      codes = values.uniq
      in_context do
        screened = sogi_other_value(code_file, codes, other)
        return screened if screened[:error]

        found = probe_dated_row(file, dfn, day)
        return found if found.is_a?(Hash)

        # S9394^AUPNSOG3 makes two UPDATE^DIE calls: the header, then the
        # values and the deletes. This file_rows is the only SOGI write,
        # one UPDATE^DIE for the whole FDA, so a refused add cannot follow
        # a delete. Mode EDIT is FILE^DIE, which applies "@" and then
        # rejects "+n".
        built = if found == :present
          existing_sogi_rows(dfn, file: file, multiple: multiple, codes: codes,
                             other: screened[:value], day: day)
        else
          new_sogi_rows(dfn, file: file, multiple: multiple, codes: codes,
                        other: screened[:value], day: day)
        end
        return built if built[:error]

        file_rows(mode: "ADD", rows: built[:rows], iens: built[:pins])
      end
    end

    # $$GI^AUTSOGI / $$SO^AUTSOGI(val,"I") returns "" for an unknown record.
    # A genuine [ERROR] reply from DDR GETS of field 1 is that answer
    # (:invalid, and the date rows are not listed). malformed: true is
    # checked first and is :lookup_failed; the message names the file and
    # field. A nil reply is :lookup_failed. DDR GETS returns a row for an
    # empty field, so a "[Data]" reply with no field 1 row is
    # :lookup_failed too: no DDR LISTER and no DDR FILER, whether or not
    # other was given. The internal CODE also decides
    # field 2: the text when it is OTH and the text is non-blank, otherwise
    # "". DDR GETS of field .02 errors: ^DD(9999999.104,.02) does not exist.
    def sogi_other_value(code_file, codes, other)
      oth = false
      codes.each do |ien|
        read = DdrFileman.gets_entry(file: code_file, iens: "#{ien},", fields: "1", flags: "I")
        return lookup_failed("DDR GETS ENTRY DATA gave no reply for ##{code_file}") if read.nil?
        return lookup_failed("DDR GETS ENTRY DATA gave a malformed reply for ##{code_file} 1") if read[:malformed]
        return invalid("#{ien} is not a code in ##{code_file}") if read[:error]
        return lookup_failed("DDR GETS ENTRY DATA gave no field 1 row for ##{code_file}") unless read[:fields].key?("1")

        oth = true if read[:fields]["1"][:internal].to_s == OTHER_CODE
      end
      return invalid("other text requires a value whose code is OTH") if other && !oth

      { value: (oth && other ? other : "") }
    end

    # $S($D(^AUPNPAT(PAT,node,EDT)):EDT,1:"+1") and ADDMBI's "?+1" when the
    # effective-date node exists. DDR LISTER on the subfile (iens ",<dfn>,",
    # fields "@;.01I", flags "IP"). A packed row is IEN-first, so its first
    # piece is the subfile subscript; that piece equaling the FileMan date
    # is :present. No such row, including an empty [Data], is :absent.
    # Legal sex and MBI file :present as EDIT and :absent as ADD. SOGI
    # files both as ADD; :present only selects the stored header IENS.
    # A nil reply, [Errors], or a reply with no [Data] line is a lookup
    # failure. GETS is not used: a missing entry replies error: true, the
    # same as a failed read.
    def probe_dated_row(file, dfn, day)
      listed = DdrFileman.lister(file: file, iens: ",#{dfn},", fields: "@;.01I", flags: "IP")
      return lookup_failed("DDR LISTER gave no reply for ##{file}") if listed.nil?
      return lookup_failed("DDR LISTER refused ##{file}") if listed[:error]

      listed[:entries].any? { |entry| entry[:ien].to_s == day.to_s } ? :present : :absent
    end

    # Caller is inside in_context. Legal sex and MBI only: those rows have
    # no "+n" value placeholders, and EDIT of an existing date works live.
    # A stored date is FILE^DIE (mode EDIT) at the date IENS; a missing
    # date is UPDATE^DIE (mode ADD) with placeholder 1 DINUM'd to the date.
    # The block receives the IENS and whether the row is new. SOGI does
    # not use this. An existing SOGI date is also mode ADD, because
    # FILE^DIE rejects the value-row "+n" placeholders after it has
    # applied "@".
    def file_dated_row(file, dfn, day)
      found = probe_dated_row(file, dfn, day)
      return found if found.is_a?(Hash)

      adding = found == :absent
      node = adding ? "+1,#{dfn}," : "#{day},#{dfn},"
      pins = adding ? { 1 => day } : {}
      file_rows(mode: (adding ? "ADD" : "EDIT"), rows: yield(node, adding), iens: pins)
    end

    # FDA for a date that is not stored yet. Does not file. Field 2 is
    # always present: S9394 sets FDA(SF,IENS,2) on every call.
    def new_sogi_rows(dfn, file:, multiple:, codes:, other:, day:)
      root = "+1,#{dfn},"
      rows = [
        { file: file, field: ".01", iens: root, value: day },
        { file: file, field: "2", iens: root, value: other.to_s }
      ]
      pins = { 1 => day }
      sogi_value_rows(rows, pins, multiple: multiple, codes: codes, parent: root)
      { rows: rows, pins: pins }
    end

    # FDA for a stored date: header at the existing subscript, field 2
    # ("" clears OTHER text already stored), "@" for each dropped value,
    # "+n" DINUM'd for each new value. Does not file. The caller sends
    # this FDA in one mode ADD call. S9394 files the header in one
    # UPDATE^DIE and the values and deletes in a second; splitting them
    # here would delete the patient's values when the add was refused.
    def existing_sogi_rows(dfn, file:, multiple:, codes:, other:, day:)
      listed = DdrFileman.lister(file: multiple, iens: ",#{day},#{dfn},", fields: ".01I", flags: "IP")
      return lookup_failed("DDR LISTER gave no reply for ##{multiple}") if listed.nil?
      return lookup_failed("DDR LISTER refused ##{multiple}") if listed[:error]

      node = "#{day},#{dfn},"
      rows = [
        { file: file, field: ".01", iens: node, value: day },
        { file: file, field: "2", iens: node, value: other.to_s }
      ]
      kept = reconcile_sogi_values(rows, listed[:entries], multiple: multiple, codes: codes, node: node)
      pins = {}
      fresh = codes.reject { |ien| kept.include?(ien.to_s) }
      sogi_value_rows(rows, pins, multiple: multiple, codes: fresh, parent: node)
      { rows: rows, pins: pins }
    end

    # Append "@" rows for value sub-entries whose .01 is not in the new
    # list. Returns the codes that stay, so the caller adds only the rest,
    # DINUM'd, onto the same FDA. Does not file.
    def reconcile_sogi_values(rows, entries, multiple:, codes:, node:)
      wanted = codes.map(&:to_s)
      kept = []
      entries.each do |entry|
        sub_ien = entry[:ien].to_s
        code = entry[:pieces].to_a.first.to_s.strip
        next if sub_ien.empty?

        if wanted.include?(code)
          kept << code
        else
          rows << { file: multiple, field: ".01", iens: "#{sub_ien},#{node}", value: "@" }
        end
      end
      kept
    end

    # S9394: FDA(SF,"?+"_CNT_IENS,.01) with RES(CNT)=the code. CNT starts at
    # 2 because placeholder 1 is the new date row. An existing date has no
    # "+" on the header, and new values still start at 2.
    def sogi_value_rows(rows, pins, multiple:, codes:, parent:)
      codes.each_with_index do |ien, index|
        number = index + SOGI_VALUE_PLACEHOLDER
        rows << { file: multiple, field: ".01", iens: "+#{number},#{parent}", value: ien.to_s }
        pins[number] = ien.to_s
      end
    end

    def file_rows(mode:, rows:, iens:)
      filer_outcome(DdrFileman.filer(mode: mode, rows: rows, iens: iens))
    end

    def filer_outcome(filed)
      return nil if filed.nil?
      return { success: true } if filed[:success]

      { success: false, error: :filer_failed, message: Array(filed[:errors]).join("\n") }
    end

    def mbi_row(entry)
      pieces = entry[:pieces] || []
      date = FilemanDateParser.parse_date(pieces[0])
      raise Client::RpcError, "DDR LISTER returned an MBI row with an unreadable effective date" unless date

      mbi = pieces[1].to_s
      raise Client::RpcError, "DDR LISTER returned an MBI row with a blank MBI" if mbi.strip.empty?

      source = pieces[2]
      unless source.nil? || source.empty? || source.match?(/\A\d+\z/)
        raise Client::RpcError, "DDR LISTER returned an MBI row with an unreadable source"
      end

      { effective_date: date, mbi: mbi, source: (source.nil? || source.empty? ? nil : source.to_i) }
    end

    def lookup_failed(message)
      { success: false, error: :lookup_failed, message: message }
    end

    def not_found(message)
      { success: false, error: :not_found, message: message }
    end

    # ADDMBI sets FDA field 2 to $G(SOURCE). FILE^DIE leaves a value already
    # stored unless the EDIT sends "@". A new row omits the field when
    # source was not given.
    def mbi_source_value(source, adding:)
      return source.to_s unless source.nil?
      return "@" unless adding

      nil
    end

    def canonical_mbi(value)
      text = value.to_s
      return nil unless text.match?(/\A[A-Za-z0-9]{11}\z/)

      text.upcase
    end

    def signed_on_duz
      client = RpmsRpc.client
      return nil unless client.respond_to?(:duz)

      text = client.duz.to_s
      text.match?(/\A[1-9]\d*\z/) ? text : nil
    end

    def patient_dfn(dfn)
      text = dfn.to_s
      text.match?(/\A[1-9]\d*\z/) ? text : nil
    end

    def positive_integers?(values)
      values.is_a?(Array) && !values.empty? && values.all? { |value| positive_integer?(value) }
    end

    def positive_integer?(value)
      value.is_a?(Integer) && value.positive?
    end

    def fileman_day(value)
      return unless value.instance_of?(Date)

      FilemanDateParser.to_fileman(value)
    end

    def in_context(&block)
      ContextScope.scoped(RpmsRpc.client, CONTEXT, &block)
    end

    def invalid(message)
      { success: false, error: :invalid, message: message }
    end

    def not_supported(message)
      { success: false, error: :not_supported, message: message }
    end

    def canonical_patient_sex(sex)
      return unless sex.is_a?(String)

      code = sex.strip.upcase
      code if PATIENT_SEX_CODES.include?(code)
    end

    def write_preferred_name(id, text)
      stored = read_internal_field(PATIENT_FILE, "#{id},", PREFERRED_NAME_FIELD)
      return stored if stored.is_a?(Hash)
      return { success: true, changed: false } if stored == text

      value = text.empty? ? "@" : text
      filed = filer_outcome(DdrFileman.filer(mode: "EDIT",
                                             rows: [ edit_row(PATIENT_FILE, PREFERRED_NAME_FIELD, "#{id},", value) ]))
      filed && filed[:success] ? { success: true, changed: true } : filed
    end

    def write_patient_sex(id, code)
      stored = read_internal_field(PATIENT_SEX_FILE, "#{id},", PATIENT_SEX_FIELD)
      return stored if stored.is_a?(Hash)

      verification = read_internal_field(PATIENT_FILE, "#{id},", SSN_VERIFICATION_FIELD)
      return verification if verification.is_a?(Hash)

      cascade = eligibility_sex_rows(id, code)
      return cascade if cascade.is_a?(Hash)

      file_sex_writes(id, code, stored: stored, verification: verification, cascade: cascade)
    end

    # DDR GETS of one internal field. A nil reply is :lookup_failed, and
    # the message names the file and field. A [Data] reply that omits the
    # field row is :lookup_failed too: an empty field still comes back as
    # a row. A reply with neither [Data] nor [ERROR] and no field rows
    # (malformed:) is :lookup_failed, and that message names the file and
    # field the same way. A genuine [ERROR] reply is :not_found.
    def read_internal_field(file, iens, field)
      read = DdrFileman.gets_entry(file: file, iens: iens, fields: field, flags: "I")
      return lookup_failed("DDR GETS ENTRY DATA gave no reply for ##{file} #{field}") if read.nil?
      return lookup_failed("DDR GETS ENTRY DATA gave a malformed reply for ##{file} #{field}") if read[:malformed]
      return not_found("no ##{file} entry at #{iens}") if read[:error]
      return lookup_failed("DDR GETS ENTRY DATA gave no #{field} row for ##{file}") unless read[:fields].key?(field)

      read[:fields][field][:internal].to_s
    end

    # #9000001 is DINUM'd to the DFN. GETS on a missing entry replies
    # error: true. A [Data] reply with no .01 row is malformed.
    def require_ihs_patient!(dfn)
      read = DdrFileman.gets_entry(file: PATIENT_FILE, iens: "#{dfn},", fields: ".01", flags: "I")
      raise Client::RpcError, "DDR GETS ENTRY DATA gave no reply for #9000001" if read.nil?
      raise Client::RpcError, "DDR GETS ENTRY DATA refused #9000001 #{dfn}" if read[:error]

      pointer = read[:fields].dig(".01", :internal).to_s.strip
      raise Client::RpcError, "no #9000001 entry for DFN #{dfn}" if pointer.empty?
    end

    def eligibility_sex_rows(dfn, sex)
      rows = []
      ELIGIBILITY_SEX.each do |target|
        iens = patient_b_iens(target[:index], dfn)
        return iens if iens.is_a?(Hash)

        iens.each do |ien|
          built = sex_rows_for(target, ien, sex)
          return built if built.is_a?(Hash)

          rows.concat(built)
        end
      end
      rows
    end

    def patient_b_iens(file, dfn)
      listed = DdrFileman.lister(file: file, fields: "@;.01I", flags: "IP", xref: "B",
                                 from: (dfn.to_i - 1).to_s, max: ELIGIBILITY_B_MAX)
      failed = lister_failure(listed, file)
      return failed if failed
      unless b_index_covers?(listed, dfn)
        return lookup_failed("DDR LISTER did not finish the ##{file} B index through DFN #{dfn}")
      end

      rows = listed[:entries].select { |entry| b_pointer(entry) == dfn }
      iens = rows.map { |entry| entry[:ien].to_s }
      unless numeric_iens?(iens)
        return lookup_failed("DDR LISTER returned a non-numeric IEN on the ##{file} B index")
      end

      iens
    end

    # The B xref is ordered by the pointed-to DFN. No MORE means the walk
    # finished. A MORE whose last row is already past this DFN means every
    # row for this patient is on the page. Anything else is incomplete:
    # the resume IEN cannot be sent on a flat DDR parameter.
    def b_index_covers?(listed, dfn)
      return true unless listed[:more]

      last = listed[:entries].reverse_each.find { |entry| !b_pointer(entry).empty? }
      return false unless last

      pointer = b_pointer(last)
      pointer.match?(/\A\d+\z/) && pointer.to_i > dfn.to_i
    end

    def b_pointer(entry)
      entry[:pieces].to_a.first.to_s.strip
    end

    def lister_failure(listed, file)
      return lookup_failed("DDR LISTER gave no reply for ##{file}") if listed.nil?
      return lookup_failed("DDR LISTER refused ##{file}") if listed[:error]

      nil
    end

    def sex_rows_for(target, ien, sex)
      return subfile_sex_rows(target, ien, sex) if target[:subfile]

      [ entry_sex_row(target, ien, sex) ]
    end

    def subfile_sex_rows(target, parent_ien, sex)
      file = target[:file]
      listed = DdrFileman.lister(file: file, iens: ",#{parent_ien},", fields: "@;.01I", flags: "IP")
      failed = lister_failure(listed, file)
      return failed if failed
      return lookup_failed("DDR LISTER did not finish ##{file} under #{parent_ien}") if listed[:more]

      subs = listed[:entries].map { |entry| entry[:ien].to_s }
      return lookup_failed("DDR LISTER returned a non-numeric IEN for ##{file}") unless numeric_iens?(subs)

      subs.map { |sub| edit_row(file, target[:field], "#{sub},#{parent_ien},", sex) }
    end

    def entry_sex_row(target, ien, sex)
      edit_row(target[:file], target[:field], "#{ien},", sex)
    end

    def numeric_iens?(iens)
      iens.all? { |ien| ien.match?(/\A[1-9]\d*\z/) }
    end

    def file_sex_writes(id, code, stored:, verification:, cascade:)
      clear_ssn = clear_ssn_verification?(stored, code, verification)
      if clear_ssn
        step = sex_edit([ edit_row(PATIENT_FILE, SSN_VERIFICATION_FIELD, "#{id},", "@") ], prior: false)
        return step unless step == :written
      end

      step = sex_edit([ edit_row(PATIENT_SEX_FILE, PATIENT_SEX_FIELD, "#{id},", code) ],
                      prior: clear_ssn, step: (clear_ssn ? patient_sex_step : nil))
      return step unless step == :written

      return { success: true } if cascade.empty?

      step = sex_edit(cascade, prior: true, step: "eligibility")
      step == :written ? { success: true } : step
    end

    def clear_ssn_verification?(stored, code, verification)
      stored.strip.upcase != code && !verification.strip.empty?
    end

    # file_sex_writes calls this for the #9000001 .23 "@" delete first, and
    # only when clear_ssn_verification? is true. That call has no step: it
    # is the first FILER call when it is sent. Then #2 .02, always. .02 has
    # no step when the delete was skipped (it is the first call) and step
    # "#2 .02" when the delete was filed. Then the eligibility cascade when
    # rows exist, step "eligibility". step is a short label for later
    # calls; it is not a public argument. Each call is its own EDIT. nil
    # only when this is the first FILER call and it gives no reply. A
    # refusal of that first call, including a reply with no [Data], is
    # :filer_failed and later calls are not sent. A refusal (success false,
    # including no [Data]) or a no-reply on .02 after the .23 delete, or on
    # the cascade, is :partial. The .02 message names #2 .02. A refusal
    # says it was not filed. A no-reply says the outcome of the last write
    # is unknown and that it may not have been filed. Both say #9000001 .23
    # was already cleared. A cascade failure names eligibility. The
    # no-reply wording "outcome of the last write is unknown" stays.
    def sex_edit(rows, prior:, step: nil)
      filed = DdrFileman.filer(mode: "EDIT", rows: rows)
      return unknown_later_sex_write(step) if filed.nil? && prior
      return nil if filed.nil?
      return :written if filed[:success]

      message = Array(filed[:errors]).join("\n")
      return { success: false, error: :filer_failed, message: message } unless prior

      { success: false, error: :partial, message: refused_sex_step(step, message) }
    end

    def patient_sex_step
      "#2 .02"
    end

    def refused_sex_step(step, message)
      lead = if step == patient_sex_step
        "#{step} was not filed and #9000001 .23 was already cleared"
      elsif step
        "#{step} was refused"
      else
        "a later one was refused"
      end
      "an earlier sex write was filed and #{lead}: #{message}"
    end

    def unknown_later_sex_write(step = nil)
      base = "an earlier sex write was filed and the outcome of the last write is unknown"
      tail = if step == patient_sex_step
        "#{step} may not have been filed and #9000001 .23 was already cleared"
      else
        step
      end
      text = tail ? "#{base}: #{tail}" : base
      { success: false, error: :partial, message: text }
    end

    def edit_row(file, field, iens, value)
      { file: file, field: field, iens: iens, value: value }
    end
  end
end

require_relative "registration_edits"
require_relative "registration_advance_directives"
