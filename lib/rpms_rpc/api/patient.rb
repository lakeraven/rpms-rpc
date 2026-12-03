# frozen_string_literal: true

require_relative "../shape"
require_relative "../reply"
require_relative "registration"
require_relative "agg"
require_relative "dg_sensitive"
require_relative "ddr_fileman"
require_relative "../context_scope"
require_relative "../phi_sanitizer"

module RpmsRpc
  # Symbolic API for patient data. Engine code calls these methods
  # instead of referencing DataMapper mappings directly.
  module Patient
    extend self
    extend Shape::Declarable

    # The option that lists DDR GETS ENTRY DATA on the pinned build, as in
    # Practitioner.
    FILEMAN_CONTEXT = "CIAV VUECENTRIC"

    # One patient, from two stock reads, and never more than either answers
    # (rpms-rpc#946):
    #
    #   name, sex, dob, ssn, age, sensitive   ORWPT SELECT (SELECT^ORWPT)
    #   ssn, dob, sex, veteran, sc_percent,   ORWPT ID INFO (IDINFO^ORWPT),
    #   ward_location, room_bed, name         merged over SELECT's
    #
    # For a sensitive record the user is not cleared for, ID INFO answers
    # "*SENSITIVE*" for the SSN and the DOB, and those values win, so ssn
    # reads "*SENSITIVE*" and dob nil. For other records ssn is the SSN as
    # stored. sensitive is SELECT's SENSITIVE piece (DG SECURITY LOG, #38.1):
    # a host opens the patient with #open (RPMS's sensitive-record check, its
    # warning and its DG SECURITY LOG entry) before it shows the record.
    # Whether a search result may show a full SSN is the host's display rule
    # (openrpms-ux S-CHT-01.1).
    def find(dfn)
      return nil if dfn.nil? || dfn.to_i <= 0

      attrs = DataMapper.patient_select.fetch_one(dfn.to_s, extras: { dfn: dfn.to_i })
      return nil unless attrs

      extended = DataMapper.patient_id_info.fetch_one(dfn.to_s)
      attrs.merge!(extended) if extended

      attrs
    end
    shape :find, resource: "patients", verb: "GET", path: "/patients/{dfn}"

    # What opening a patient answered (#open). status is :open, :acknowledge
    # or :refused; code is PTSEC^DGSEC4's; messages are RPMS's own lines, the
    # warning or the reason, [] when it has none.
    Opening = Data.define(:status, :code, :messages) do
      def open? = status == :open
      def needs_acknowledgment? = status == :acknowledge
      def refused? = status == :refused
    end

    # PTSEC^DGSEC4's codes, as #open reads them.
    OPENING_STATUS = { 0 => :open, 1 => :open, 2 => :acknowledge, 3 => :refused, 4 => :refused, 5 => :refused }.freeze

    # Opens a patient the way VueCentric does before it shows any of the
    # chart: RPMS's own sensitive-record check, then, once the user chooses
    # to go on, its access log. An app opens the patient this way before it
    # reads that patient's records.
    #
    #   opening = Patient.open(dfn)
    #   opening.status  :open         go on; messages is a warning to show, or []
    #                   :acknowledge  show messages (the warning) and ask the user
    #                                 whether to go on
    #                   :refused      show messages (RPMS's reason); open nothing
    #
    #   Patient.open(dfn, acknowledge: true)  # the user chose to go on
    #
    # The check is DG SENSITIVE RECORD ACCESS (PTSEC^DGSEC4), sent the DFN
    # alone, as VueCentric sends it. Its code decides:
    #
    #   0  not sensitive: :open
    #   1  sensitive, and the user holds DG SENSITIVITY: :open with the
    #      warning; PTSEC logs the access in DG SECURITY LOG (#38.1) itself
    #   2  sensitive, and the user does not hold that key: :acknowledge
    #   3  the user's own record, 4 the user's NEW PERSON entry has no SSN,
    #   5  the user is restricted from this patient: :refused
    #
    # acknowledge: true is the user's choice to go on, made after seeing the
    # warning. The check runs again and, when its code is still 2, DG
    # SENSITIVE RECORD BULLETIN (NOTICE^DGSEC4) is sent the DFN alone: RPMS
    # logs the access in DG SECURITY LOG and sends its bulletin (ACTION 3,
    # the routine's default), and the answer is :open. Any other code answers
    # as it does without acknowledge:, and sends no bulletin. So the log
    # records a decision the user made, and a host that keeps nothing between
    # the warning and the choice still logs only what RPMS asks it to.
    #
    # Both RPCs run under OR CPRS GUI CHART (DgSensitive::CONTEXT), which the
    # build lists them in; a user whose account lacks it is refused
    # (Client::RpcRefusedError). A DFN that is not a positive integer raises
    # ArgumentError and sends nothing. A check that answers no documented
    # code (-1, no reply, another value), or a bulletin RPMS does not file,
    # raises Client::RpcError: nothing was decided, so nothing opens.
    def open(dfn, acknowledge: false)
      id = Agg.canonical_dfn(dfn)
      raise ArgumentError, "DFN must be a positive integer" unless id

      client = RpmsRpc.client
      ContextScope.scoped(client, DgSensitive::CONTEXT) do
        opening = check_opening(client, id)
        if acknowledge && opening.needs_acknowledgment?
          record_access(id)
          opening = opening.with(status: :open)
        end
        opening
      end
    end
    shape :open, resource: "patients", verb: "POST", path: "/patients/{dfn}/open"

    # DG SENSITIVE RECORD ACCESS, sent the DFN alone, read as an Opening.
    def check_opening(client, id)
      checked = DgSensitive.parse_access_reply(client.call_rpc(DgSensitive::ACCESS_RPC, id))
      status = checked && OPENING_STATUS[checked[:result]]
      raise Client::RpcError, "DG SENSITIVE RECORD ACCESS answered no documented code" unless status

      Opening.new(status: status, code: checked[:result], messages: checked[:messages])
    end
    private :check_opening

    # DG SENSITIVE RECORD BULLETIN, sent the DFN alone: the log entry and the
    # bulletin. Raises unless RPMS answers that it filed them.
    def record_access(id)
      logged = DgSensitive.parse_bulletin_result(DataMapper.dg_sensitive_bulletin.fetch_scalar(id))
      raise Client::RpcError, "DG SENSITIVE RECORD BULLETIN did not record the access" unless logged && logged[:success]
    end
    private :record_access

    # ORWPT LIST ALL (LISTALL^ORWPT): ONE PAGE of the PATIENT "B" (name)
    # index, in index order, starting AT the text. It is not a filter (#352):
    #
    #   - the page is at most 44 rows and runs past the names that begin with
    #     the text: search("MOUSE") also lists NIGHTSHADE,FINLEY;
    #   - names are stored upper-case, so lower-case text collates after every
    #     name and answers [];
    #   - each row is { dfn:, name: } and nothing else.
    #
    # A caller that wants only matching names filters the page itself. For a
    # division-aware lookup use #lookup.
    def search(name_pattern)
      DataMapper.patient_list.fetch_many(page_start(name_pattern.to_s), "1")
    end
    shape :search, resource: "patients", verb: "GET", path: "/patients"

    # AGG LOOKUP PATIENTS — the IHS division-aware lookup (FND^AGGPTLKP).
    #
    # Prefer this over #search on a multi-divisional RPMS: stock
    # ORWPT LIST ALL has no division screen, so it returns patients from
    # every division to a user scoped to one.
    #
    #   all_divisions:    search beyond the caller's division (ALL)
    #   include_inactive: include patients inactive at the division (INAC)
    #   type:             search type code; "" searches all cross-references
    #
    # AGGPTLKP has NO result-limit parameter. A limit passed positionally
    # would land on ALL or INAC and silently widen the search instead of
    # narrowing it, so it is refused rather than accepted and ignored.
    #
    # The gem gives an SSN only as its last four digits, ssn_last4, whether
    # the reply carries the whole number or a masked one. ssn is always nil,
    # and ssn_masked is true when the reply carried an SSN.
    # require_response: registration needs a complete header and valid rows;
    # an unreadable reply must never look like permission to create a patient.
    def lookup(text, type: "", all_divisions: false, include_inactive: false, require_response: false, **opts)
      if opts.key?(:limit)
        raise ArgumentError,
              "AGG LOOKUP PATIENTS has no result-limit parameter; a limit " \
              "passed positionally sets ALL or INAC and widens the search"
      end
      raise ArgumentError, "search text is required" if text.to_s.strip.empty?

      rows = in_aggrpc { fetch_lookup_rows(
        DataMapper.patient_lookup_agg,
        text.to_s,
        type.to_s,
        all_divisions ? "1" : "",
        include_inactive ? "1" : "",
        require_response: require_response
      ) }

      rows.map { |row| normalize_lookup_row(row) }
    end
    shape :lookup, resource: "patients", verb: "GET", path: "/patients/lookup"

    # ORWPT FULLSSN (FULLSSN^ORWPT) reads the "SSN" index by exact value, and
    # the index holds the SSN without punctuation ("000009999", or
    # "000009999P" for a pseudo-SSN). Punctuation in the SSN given here is
    # stripped before the call, so "000-00-9999" finds the same patient (#352).
    def find_by_ssn(ssn)
      bare = ssn.to_s.gsub(/[^0-9A-Za-z]/, "")
      return nil if bare.empty?

      DataMapper.patient_ssn.fetch_one(bare)
    end
    shape :find_by_ssn, resource: "patients", verb: "GET", path: "/patients/by-ssn"

    # Register a new patient via RpmsRpc::Registration, which delegates to
    # the IHS AG package (AGG ADD NEW PATIENT / AGG UPDATE PATIENT under
    # AGGRPC). There is no stock-VistA composition fallback: VAFC VOA ADD
    # PATIENT is served by no context on RPMS (rpms-rpc#409).
    #
    # See RpmsRpc::Registration.register for the attrs contract and the HRN
    # policy (Registration.hrn_mode). Returns
    #   { success: true, dfn:, created:, events_not_sent: } on success,
    #   { success: false, error: Symbol, message: } on rejection
    #     (:duplicate_identity with candidate_dfns; :identity_unverifiable;
    #      :agg_rejected / :hrn_file_failed / :hrn_already_assigned;
    #      :frame_too_long, a value over the wire's framing limit, refused
    #      before the patient is created), or
    #   nil when the add gives no response. A missing lookup response is
    #   :identity_unverifiable and never authorizes an add. Only literal
    #   allow_duplicate: true overrides reviewed lookup candidates.
    #
    # Over CIA the duplicate lookup needs a BmxClient signed on as the same
    # user, scoped with Registration.with_lookup_client; without one,
    # registration is :identity_unverifiable and sends nothing (see
    # Registration.register, rpms-rpc#609).
    def register(attrs)
      Registration.register(attrs)
    end
    shape :register, resource: "patients", verb: "POST", path: "/patients"

    # Update a patient through AG: AGG UPDATE PATIENT, one call per AG
    # window touched, under AG's edit lock (rpms-rpc#381). Takes named
    # attributes (phone_home:, email:, community_ien:, ...); see
    # RpmsRpc::Registration.update for the attribute table, value forms and
    # return shape. Attributes AG does not file raise
    # Registration::AttributeNotOfferedError before anything is sent.
    def update(dfn, **attrs)
      Registration.update(dfn, **attrs)
    end
    shape :update, resource: "patients", verb: "PUT", path: "/patients/{dfn}"

    # A patient's registration as AG's Personal Detail and Address windows show
    # it (AGG BUILD WINDOW DISPLAY). See RpmsRpc::Registration.record.
    def registration_record(dfn)
      Registration.record(dfn)
    end
    shape :registration_record, resource: "patients", verb: "POST", path: "/patients/{dfn}/registration-record"

    # Field 0 of the BEHOPTPC GETBDP row that names the designated primary
    # provider. Compared exactly after surrounding whitespace is stripped.
    DESIGNATED_PRIMARY_PROVIDER_LABEL = "DESIGNATED PRIMARY PROVIDER"

    # ORWPT CWAD after surrounding whitespace is stripped: only the letters
    # C, W, A, and D, including none of them. Anything else is not a CWAD scalar.
    CWAD_LETTERS = /\A[CWAD]*\z/

    # Chart-banner projection per issue #60 contract:
    #
    #   { name:, dob:, sex:, mrn:, age:, allergy_flag:, ad_flag:, primary_provider: }
    #
    # Composed from three RPCs:
    #   - BEHOPTCX PTINFO         (name, sex, DOB raw, MRN, primary provider name)
    #   - BEHOPTPC GETBDP         (one row per designated-provider category,
    #                              alphabetical)
    #   - ORWPT CWAD              (Crises/Warnings/Allergies/Directives flags)
    #
    # ORWPT CWAD is CWAD^ORWPT (formals Y,DFN). All three run on the caller's
    # option: CIAV VUECENTRIC lists ORWPT CWAD as well as OR CPRS GUI CHART,
    # and the broker refuses binding an option the user does not hold, so
    # binding OR CPRS GUI CHART refused every user without it (the personas
    # included). The scalar is stripped before the flags are read. Nil or
    # empty is both flags false. allergy_flag is A and ad_flag is D only
    # when the stripped scalar matches CWAD_LETTERS.
    #
    # :primary_provider is the GETBDP row whose label (field 0), compared
    # exactly after surrounding whitespace is stripped, is
    # DESIGNATED_PRIMARY_PROVIDER_LABEL. When there is no such row, or its
    # provider name is blank (only [[:space:]], including U+00A0), the PTINFO
    # primary provider is used. The GETBDP read fails closed — nothing is
    # parsed, the PTINFO primary provider is used, and it does not raise —
    # when Reply.altered? is true, or when a line parse_many would parse is
    # not valid UTF-8, or still contains a C0 control or U+FFFD after leading
    # spaces and C0 controls are stripped, or is an error row. Those lines are
    # the Array elements, or a String split on /\r?\n/. $C(30) and $C(31)
    # still cannot hide an error row.
    #
    # Returns nil for an invalid (nil / zero / negative) DFN, and when PTINFO
    # gives nothing unless a usable designated primary provider name was
    # found. A broker that does not serve one of the three RPCs raises
    # RpcNotAvailableError, one that serves it but not to this user raises
    # RpcRefusedError, and an M error raises RpcError (#363). A failed CWAD
    # read raises the same way and is never turned into false flags. The
    # ORWPT CWAD scalar is stripped first: nil or empty means both flags
    # false; a value matching CWAD_LETTERS (\A[CWAD]*\z) sets allergy_flag
    # when it includes A and ad_flag when it includes D; any other value
    # raises RpcError. That message names ORWPT CWAD and does not include
    # the raw reply, which may carry patient data.
    def brief_header(dfn)
      return nil if dfn.nil? || dfn.to_i <= 0

      ptinfo   = DataMapper.patient_ptinfo.fetch_one(dfn.to_s)
      bdp_rows = designated_provider_rows(dfn)
      designated = bdp_rows.find { |row| row[:label].to_s.strip == DESIGNATED_PRIMARY_PROVIDER_LABEL }
      name = designated && designated[:provider_name]
      name = nil if name.nil? || name.match?(/\A[[:space:]]*\z/)
      return nil if ptinfo.nil? && name.nil?

      cwad = DataMapper.patient_cwad.fetch_scalar(dfn.to_s).to_s.strip
      unless cwad.match?(CWAD_LETTERS)
        raise Client::RpcError, "ORWPT CWAD reply is not CWAD letters"
      end
      dob  = FilemanDateParser.parse_date(ptinfo && ptinfo[:dob_raw])
      provider = name || (ptinfo && ptinfo[:primary_provider])

      {
        name:             ptinfo && ptinfo[:name],
        dob:              dob,
        sex:              ptinfo && ptinfo[:sex],
        mrn:              ptinfo && ptinfo[:mrn],
        age:              age_from(dob),
        allergy_flag:     cwad.include?("A"),
        ad_flag:          cwad.include?("D"),
        primary_provider: provider,
        # PTINFO piece 9, PTSEC^DGSEC4's code for this user (#946): any code but 0
        # means the host opens the patient with #open (the sensitive-record check) before display.
        sensitive:        ptinfo && ptinfo[:sensitive_code].to_i.positive?
      }
    end
    # Active Patient Record Flags, the banner item BEHOCACV CWAD reports as "F"
    # and ORWPT CWAD does not. ORPRF HASFLG is HASFLG^ORPRF, on the caller
    # option: CIAV VUECENTRIC and OR CPRS GUI CHART both list it. It reads
    # $$GETACT^DGPFAPI, so only ACTIVE assignments answer: one row per flag,
    # id^flag name^1 for a national (Category I) flag. A patient with no flag
    # answers nothing, which is []. Returns [] for an invalid DFN. A safety flag
    # must not read as absent because the reply was bad: a row that is not that
    # shape raises RpcError, which names the RPC and not the raw reply.
    def flags(dfn)
      return [] if dfn.nil? || dfn.to_i <= 0

      DataMapper.patient_record_flags.fetch_many(dfn.to_s).map do |flag|
        unless flag[:id].to_s.match?(/\A\d+\z/) && !flag[:name].to_s.strip.empty?
          raise Client::RpcError, "ORPRF HASFLG reply is not a flag row"
        end

        { name: flag[:name], national: flag[:category].to_s == "1" }
      end
    end
    shape :flags, resource: "patients", verb: "GET", path: "/patients/{dfn}/flags"

    POSTING_KINDS = { "A" => :allergies, "C" => :crisis_note, "W" => :clinical_warning,
                      "D" => :advance_directive, "F" => :record_flag }.freeze

    # The patient's postings, as VueCentric's postings component lists them
    # behind the CWAD letters: BEHOCACV LIST (LIST^BEHOCACV). The TIU
    # postings come first (ENCOVER^TIUPP3: a known-allergies line, then
    # crisis notes, clinical warnings and advance directives, each a TIU
    # DOCUMENT #8925), then each active patient record flag:
    #
    #   postings(dfn) => [{ kind:, ien:, title:, modifier:, date: }, ...]
    #
    # kind is :allergies, :crisis_note, :clinical_warning,
    # :advance_directive or :record_flag; ien is the TIU DOCUMENT (or, for a
    # flag, the PRF ASSIGNMENT #26.13) IEN, nil on the allergies line; title
    # the document title or the flag name; modifier the posting's text or
    # the flag type; date a Time or Date. A row of another kind raises
    # Client::RpcError.
    def postings(dfn)
      return [] unless dfn.to_s.match?(/\A[1-9]\d*\z/)

      DataMapper.patient_postings.lines!(dfn.to_s).map do |line|
        ien, letter, title, modifier, date = line.split("^", -1)
        kind = POSTING_KINDS[letter]
        raise Client::RpcError, "BEHOCACV LIST answered a row of kind #{letter.inspect}" unless kind

        { kind: kind, ien: ien.to_s.match?(/\A[1-9]\d*\z/) ? ien.to_i : nil, title: title.to_s.empty? ? nil : title,
          modifier: modifier.to_s.empty? ? nil : modifier, date: FilemanDateParser.parse_datetime_or_date(date.to_s) }
      end
    end
    shape :postings, resource: "patients", verb: "GET", path: "/patients/{dfn}/postings"

    # The patient's address and phones as VueCentric's patient context reads
    # them: BEHOPTCX PTINFO1 (PTINFO1^BEHOPTCX), in CIAV VUECENTRIC.
    #
    #   address_and_phones(dfn)
    #     => { street: ["123 MAIN ST"], city:, state:, zip:, county:,
    #          home_phone:, work_phone:, cell_phone:, email: }
    #
    # The address is the one ADD^VADPT gives (BEHOPTCX.m:35-41): STREET
    # lines 1-3 (the blank ones left out), CITY, STATE by name, ZIP and
    # COUNTY by name; the temporary address when one is in effect. The
    # phones and email are PATIENT (#2) .131 PHONE NUMBER [RESIDENCE], .132
    # PHONE NUMBER [WORK], .134 PHONE NUMBER [CELLULAR] and .133 EMAIL
    # ADDRESS. A blank piece is nil. nil when every piece is blank, as for a
    # patient not on file, and, with nothing sent, for an id that is not a
    # positive integer. #address and #contact read the same fields with DDR.
    def address_and_phones(dfn)
      return nil unless dfn.to_s.match?(/\A[1-9]\d*\z/)

      line = DataMapper.patient_address_and_phones.lines!(dfn.to_s).first.to_s
      pieces = line.split("^", -1).map { |piece| piece.strip.empty? ? nil : piece.strip }
      return nil if pieces.none?

      street1, street2, street3, city, state, zip, county, home, work, cell, email = pieces
      { street: [ street1, street2, street3 ].compact, city: city, state: state, zip: zip, county: county,
        home_phone: home, work_phone: work, cell_phone: cell, email: email }
    end
    shape :address_and_phones, resource: "patients", verb: "GET", path: "/patients/{dfn}/address-and-phones"

    # The patient's remote treating facilities, as VueCentric's remote data
    # list shows them: ORWCIRN FACLIST (FACLIST^ORWCIRN), in OR CPRS GUI
    # CHART.
    #
    #   remote_facilities(dfn) => { facilities: [{ station:, name: }, ...], unavailable: nil }
    #
    # When there is no remote data to offer the routine answers one
    # -1^reason row (no CIRN MPI, no remote data view, the ORWRP CIRN REMOTE
    # DATA ALLOW parameter off, or only local data): { facilities: [],
    # unavailable: reason }. nil, with nothing sent, for a DFN that is not a
    # positive integer. A row that is neither raises Client::RpcError.
    def remote_facilities(dfn)
      return nil unless dfn.to_s.match?(/\A[1-9]\d*\z/)

      mapping = DataMapper.patient_remote_facilities
      client = RpmsRpc.client
      reply = mapping.in_context(client) { client.call_rpc(mapping.rpc_name, dfn.to_s) }
      lines = Array(reply.is_a?(String) ? reply.split(/\r\n|\r|\n/) : reply).map(&:to_s).reject(&:empty?)
      if (reason = lines.first.to_s[/\A-1\^(.+)\z/, 1])
        return { facilities: [], unavailable: reason }
      end

      facilities = lines.map do |line|
        station, name = line.split("^", -1)
        raise Client::RpcError, RpmsRpc.sanitize_error("ORWCIRN FACLIST answered #{line.inspect}, not a facility row") if station.to_s.empty? || name.to_s.empty?

        { station: station, name: name }
      end
      { facilities: facilities, unavailable: nil }
    end
    shape :remote_facilities, resource: "patients", verb: "GET", path: "/patients/{dfn}/remote-facilities"

    shape :brief_header, resource: "patients", verb: "POST", path: "/patients/{dfn}/brief-header"

    # Patient telecom (FHIR Patient.telecom source) — home / work / cell /
    # other phone + email, read via the registered generic FileMan read
    # (DDR GETS ENTRY DATA — GETSC^DDR2: DDR2.m:17-43): PATIENT (#2) fields
    # .131 / .132 / .134, and IHS PATIENT (#9000001) 1801 OTHER PHONE and
    # 1802 CURRENT EMAIL ADDRESS. Email is read where AG files it: AG's
    # Address window maps AGGPTEML to #9000001 1802 and keeps the previous
    # ones in 9000001.82 (EML^AGGUL1); no AG window files #2 .133, so
    # update and read use 1802 (rpms-rpc#381). Piece↔field identity for the
    # ^DPT(DFN,.13) node is cited from three independent corpus readers:
    #   piece 1 = .131 residence phone, piece 2 = .132 work phone,
    #   piece 3 = .133 email, piece 4 = .134 cellular
    #   (PTINFO1^BEHOPTCX: BEHOPTCX.m:34-41 — header
    #    "Phone(Res)^Phone(Work)^Phone(Cell)^Email" built from pieces
    #    1,2,4,3; DGRRPSAM.m:84-88 home=1/work=2; BQIPLADR.m:76).
    #
    # Why DDR and not a purpose-built RPC: the full corpus×registry sweep
    # of ^DPT(*,.13) readers found NO registered purpose-built RPC that
    # returns the phone as a structured patient read —
    #   BEHOPTCX PTINFO  — 20-piece identity bundle, no .13 data
    #                      (PTINFO^BEHOPTCX: BEHOPTCX.m:7-31)
    #   BEHOPTCX PTINFO1 — has these fields, and was NOT in the #8994
    #                      registry then (.broker_dumps_8994_20260607.txt
    #                      has PTINFO/PTINQ/LAST/... only); the openrpms
    #                      releases register it, in CIAV VUECENTRIC only,
    #                      and #address_and_phones reads it (rpms-rpc#957)
    #   BEHOPTCX PTINQ   — report text, not structured
    #   DGRR GET PATIENT SERVICES DATA — home+work only, XML envelope
    #                      (DGRRPSAM.m:35-37), no cellular
    #   VEN ASQ GET DATA — home phone only, "|"-delimited ASQ projection
    #                      (DATA^VENPCCQ: VENPCCQ.m:180-213)
    #   BQI MAIL MERGE LIST — home/work in iCare BMX mail-merge format,
    #                      executes ^APCLVSTS print templates (BQIPLADR.m)
    #   BSDX WAITLIST    — waitlist rows, not a patient read (BSDX36.m:42)
    # The cellular phone (.134) in particular is served by NO purpose-built
    # registered RPC. DDR GETS ENTRY DATA is registered, already driven by
    # this gem (RpmsRpc::Registration), and returns all four structured.
    #
    # Returns { dfn:, phone_home:, phone_work:, phone_cell:, phone_other:,
    # email: } (missing values nil), or nil when the DFN is not a positive
    # whole number (the same guard as Practitioner#roles — a non-integer
    # never reaches the wire), the broker gives no response, or FileMan
    # errors on either read, so callers can distinguish "no phone on file"
    # from "unreachable". AG pairs every PATIENT with an IHS PATIENT entry
    # (AG71A1.m:138), so a missing #9000001 entry is a failed read too.
    # Both reads bind FILEMAN_CONTEXT and restore the caller's option.
    def contact(dfn)
      return nil unless dfn.to_s.match?(/\A\d+\z/) && dfn.to_i.positive?

      patient = nil
      ihs = nil
      ContextScope.scoped(RpmsRpc.client, FILEMAN_CONTEXT) do
        patient = telecom_fields("2", dfn, ".131;.132;.134")
        ihs = telecom_fields(Registration::PATIENT_FILE, dfn, "1801;1802") unless patient.nil?
      end
      return nil if patient.nil? || ihs.nil?

      {
        dfn:         dfn.to_i,
        phone_home:  external(patient, ".131"),
        phone_work:  external(patient, ".132"),
        phone_cell:  external(patient, ".134"),
        phone_other: external(ihs, "1801"),
        email:       external(ihs, "1802")
      }
    end
    shape :contact, resource: "patients", verb: "POST", path: "/patients/{dfn}/contact"

    # Mailing address on PATIENT (#2), read via the registered generic
    # FileMan read (DDR GETS ENTRY DATA — GETSC^DDR2), the same path as
    # #contact. The DD fields were read from the live data dictionary on
    # the bcer-9.0 container per issue #294, and a live spec has not yet
    # proven them (ADR 0009):
    #
    #   .111 STREET ADDRESS [LINE 1]
    #   .112 STREET ADDRESS [LINE 2]
    #   .113 STREET ADDRESS [LINE 3]
    #   .114 CITY
    #   .115 STATE (P5, pointer to STATE #5; external is the NAME)
    #   .116 ZIP CODE
    #   .1112 ZIP+4 (accepts 5 to 20 characters; ZIPOUT^VAFADDR prints
    #         12345 or 12345-6789, so the value is the WHOLE ZIP+4)
    #
    # state is the .115 external. state_ien is the .115 internal as an
    # Integer, nil when empty or not a positive whole number. The
    # abbreviation is not resolved from STATE #5.
    #
    # Returns { dfn:, line1:, line2:, line3:, city:, state:, state_ien:,
    # zip:, zip_plus4: } (missing values nil), or nil when the DFN is not a
    # positive whole number (the same guard as Practitioner#roles), the
    # broker gives no reply, FileMan errors, or the reply has no field
    # rows. The read binds FILEMAN_CONTEXT and restores the caller's option.
    def address(dfn)
      return nil unless dfn.to_s.match?(/\A\d+\z/) && dfn.to_i.positive?

      fields = ContextScope.scoped(RpmsRpc.client, FILEMAN_CONTEXT) do
        telecom_fields("2", dfn, ".111;.112;.113;.114;.115;.116;.1112")
      end
      return nil if fields.nil?

      {
        dfn:       dfn.to_i,
        line1:     external(fields, ".111"),
        line2:     external(fields, ".112"),
        line3:     external(fields, ".113"),
        city:      external(fields, ".114"),
        state:     external(fields, ".115"),
        state_ien: internal_ien(fields, ".115"),
        zip:       external(fields, ".116"),
        zip_plus4: external(fields, ".1112")
      }
    end
    shape :address, resource: "patients", verb: "POST", path: "/patients/{dfn}/address"

    # DEPRECATED (rpms-rpc#486): use Registration.race_ethnicity, which reads
    # the RACE INFORMATION multiple (#2.02) and how each race was collected.
    # This method warns once per process, keeps working for one release, and
    # is removed in the release after that.
    #
    # PATIENT (#2) field .06 RACE is P10'X. Its input transform is
    # historical-only ("ENTRY OF DATA NOT ALLOWED") but the value is
    # readable, via DDR GETS ENTRY DATA the same way as #address. It holds
    # one race; a patient's races are in the multiple.
    #
    # Returns { dfn:, race: } (the external value, or nil when empty), or
    # nil when the DFN is not a positive whole number (the same guard as
    # Practitioner#roles), the broker gives no reply, FileMan errors, or
    # the reply has no field rows. The read binds FILEMAN_CONTEXT and
    # restores the caller's option.
    def race(dfn)
      warn_race_deprecated
      return nil unless dfn.to_s.match?(/\A\d+\z/) && dfn.to_i.positive?

      fields = ContextScope.scoped(RpmsRpc.client, FILEMAN_CONTEXT) do
        telecom_fields("2", dfn, ".06")
      end
      return nil if fields.nil?

      { dfn: dfn.to_i, race: external(fields, ".06") }
    end
    shape :race, resource: "patients", verb: "POST", path: "/patients/{dfn}/race"

    RACE_DEPRECATION = "RpmsRpc::Patient.race is deprecated and will be removed in the next release: " \
                       "use RpmsRpc::Registration.race_ethnicity(dfn), which reads every race on file " \
                       "(rpms-rpc#486)"

    # Warns once per process, pointing at the caller's line.
    def warn_race_deprecated
      return if @race_deprecation_warned

      @race_deprecation_warned = true
      Kernel.warn(RACE_DEPRECATION, uplevel: 2)
    end
    private :warn_race_deprecated

    # The parsed fields of one DDR GETS ENTRY DATA read, or nil when it
    # failed. A reply that parsed NO field rows is a failed read, not
    # "nothing on file": a GETS^DIQ read of an existing entry returns one row
    # per requested field even when the values are empty.
    def telecom_fields(file, dfn, fields)
      reply = DdrFileman.gets_entry(file: file, iens: "#{dfn.to_i},", fields: fields, flags: "IE")
      return nil if reply.nil? || reply[:error] || reply[:fields].empty?

      reply[:fields]
    end

    private :telecom_fields

    # Compute integer years between dob and today. `today:` is a keyword arg
    # for testability — production callers omit it and get Date.today.
    # Default is `nil` (not `Date.today`) so the nil-DOB guard runs before
    # touching the Date constant, keeping the helper safe even if `Date`
    # hasn't been required by the caller.
    # AGG LOOKUP PATIENTS is a GLOBAL ARRAY (return type 4) reply: FND^AGGPTLKP
    # sets DATA=$NA(^TMP("AGGPTLK",UID)) (AGGPTLKP.m:7), so the broker sends a
    # typed header followed by $C(30)-separated records, ending at $C(31).
    #
    # $C(30) WAS the CIA EOD until #241 moved the terminator to \x7f, so the
    # default read_until_raw(EOD) used to stop at the header row and lose every
    # patient — on the wire only; seeded tests still passed, which is how that
    # survived review. CiaClient reads to the $C(31) sentinel in
    # #call_rpc_global_array; RpmsRpc::Agg routes its AGG RPCs the same way
    # (Agg#call_array). That remains the correct read: it is framed by the
    # sentinel rather than relying on the terminator not colliding.
    LOOKUP_RECORD_SEP = "\x1e" # $C(30) — record separator
    LOOKUP_ARRAY_END  = "\x1f" # $C(31) — end-of-array sentinel
    LOOKUP_ACK        = "\x00" # broker ack byte after the sequence echo

    # AGG LOOKUP PATIENTS is registered under the AGGRPC option only, so under
    # any other context (CIAV VUECENTRIC, what a CIA sign-on binds) the broker
    # refuses it. Bind AGGRPC for the call and restore the caller's context, as
    # RpmsRpc::Agg does for every AGG RPC; nesting inside Agg is free.
    def in_aggrpc(&block)
      client = RpmsRpc.client
      return block.call unless client.respond_to?(:with_context)

      client.with_context(Agg::CONTEXT, &block)
    end
    private :in_aggrpc

    def fetch_lookup_rows(mapping, *params, require_response: false)
      client = RpmsRpc.client
      raw = if client.respond_to?(:call_rpc_global_array)
        client.call_rpc_global_array(mapping.rpc_name, *params)
      else
        client.call_rpc(mapping.rpc_name, *params)
      end

      decoded = decode_global_array(raw)
      validate_lookup_reply!(decoded) if require_response
      lines, altered = lookup_lines(decoded)
      # The framed blob is split into rows BEFORE the flag is read, so a row's
      # flag has to come from the reply as a whole: when the reply says it
      # replaced a byte, every row holding the replacement character is
      # altered (rpms-rpc#463).
      if Reply.altered?(raw)
        altered |= lines.each_index.select { |i| lines[i].to_s.include?(Reply::REPLACEMENT) }
      end
      mapping.parse_many_flagged(lines, altered)
    end
    private :fetch_lookup_rows

    # [rows, altered_indexes] for what decode_global_array returned: record
    # rows, an ordinary newline-delimited body, or nothing. A "-1^message"
    # error body yields no rows, as DataMapper#parse_many treats it.
    def lookup_lines(decoded)
      return [ [], [] ] if decoded.is_a?(String) && decoded.start_with?("-1^")

      Reply.lines_with_altered(decoded)
    end
    private :lookup_lines

    # HDR^AGGPTLKP has nine columns, with two optional community columns.
    # Validate before DataMapper skips headers or coerces malformed values.
    def validate_lookup_reply!(decoded)
      rows = (decoded.is_a?(Array) ? decoded : decoded.to_s.split(/\r?\n/)).reject { |row| row.to_s.empty? }
      header = rows.shift.to_s.split("^", -1)
      expected = %w[I00010DFN T00030PATIENT_NAME T00030HRN T00009SSN D00030DOB D00030DOD T00003SENS_FLAG T01024ALIAS T00001INACTIVE]
      unless header == expected || header == expected + %w[T00030COMM T00030MOMDN]
        raise Client::RpcError, "AGG LOOKUP PATIENTS did not return a patient header"
      end
      rows.each do |row|
        fields = row.to_s.split("^", -1)
        unless fields.length == header.length && fields.first.match?(/\A[1-9]\d*\z/)
          raise Client::RpcError, "AGG LOOKUP PATIENTS returned an invalid patient row"
        end
      end
    end
    private :validate_lookup_reply!

    # Returns the record lines when the reply carries global-array framing, or
    # the payload untouched when it does not — a client without
    # #call_rpc_global_array answers with an ordinary newline-delimited body,
    # which parse_many splits itself.
    def decode_global_array(raw)
      # XwbClient/BmxClient answer with an Array from split_response, and with
      # word wrap off a type-4 reply arrives as ONE element holding the whole
      # framed blob — join before looking for framing, or it reads as a single
      # unparseable row. A reply with no framing falls through to the
      # unchanged return below.
      body = raw.is_a?(Array) ? raw.join : raw
      return raw unless body.is_a?(String)

      body = body.split(LOOKUP_ACK, 2).last.to_s if body.include?(LOOKUP_ACK)
      body = body.split(LOOKUP_ARRAY_END, 2).first.to_s
      return raw unless body.include?(LOOKUP_RECORD_SEP)

      # The broker writes every node as `W @X,EOL,!` (CIANBACT.m:122), so
      # framing bytes can follow each $C(30): EOL is $C(13) when the #8994
      # entry has word wrap on and empty when it does not, and what `!` itself
      # emits depends on the device. Reviews of this path have read those bytes
      # differently, so rather than depend on one reading, every combination is
      # handled — CRLF, bare LF, bare CR, and none at all. Left unstripped they
      # lead the next record and trail the last as a bare separator, reaching
      # normalize_lookup_row as a blank DFN and raising.
      #
      # Stripped by byte prefix, not regex: these rows may hold non-UTF-8 name
      # bytes and a regex over them raises. Only a LEADING feed goes — a
      # newline inside a field is data and is left alone.
      body.split(LOOKUP_RECORD_SEP).filter_map do |row|
        row = row.delete_prefix("\r\n").delete_prefix("\n").delete_prefix("\r")
        row unless row.empty?
      end
    end

    def normalize_lookup_row(row)
      dfn = row[:dfn_raw].to_s.strip
      unless dfn.match?(/\A\d+\z/)
        raise Client::RpcError,
              "AGG LOOKUP PATIENTS returned a non-numeric DFN (#{PhiSanitizer.sanitize_message(dfn)}) " \
              "— an M error arriving as a data row, not a patient"
      end

      ssn = row[:ssn_raw].to_s.strip

      {
        dfn: dfn.to_i,
        name: row[:name],
        hrn: row[:hrn],
        # Never the whole number: the last four digits, from the whole number or
        # the masked form, and nil when the reply carries none.
        ssn: nil,
        ssn_masked: !ssn.empty?,
        ssn_last4: ssn[/(\d{4})\z/, 1],
        dob: row[:dob],
        dod: row[:dod],
        sens_flag: row[:sens_flag],
        # AGG LOOKUP's SENS_FLAG (Y for a sensitive record), as a boolean (#946).
        sensitive: row[:sens_flag].to_s.strip.upcase == "Y",
        alias: row[:alias],
        inactive: row[:inactive_raw].to_s.strip.upcase == "Y",
        community: row[:community],
        mothers_maiden_name: row[:mothers_maiden_name],
        # True when any text of this row had a byte replaced to become valid
        # UTF-8; a caller matching on the name must refuse an altered row.
        altered: row[:altered] == true
      }
    end

    def age_from(dob, today: nil)
      return nil if dob.nil?
      today ||= Date.today
      years = today.year - dob.year
      years -= 1 if today.month < dob.month || (today.month == dob.month && today.day < dob.day)
      years
    end
    private :age_from

    private

    # BEHOPTPC GETBDP rows for the chart banner, from one call. nil or an
    # empty reply is no rows. An altered reply, invalid UTF-8, a C0 control
    # or U+FFFD left after leading framing is stripped, or an error row fails
    # the read so nothing is parsed. Otherwise the mapping parses it.
    def designated_provider_rows(dfn)
      mapping = DataMapper.patient_designated_provider
      response = mapping.in_context { RpmsRpc.client.call_rpc(mapping.rpc_name, dfn.to_s) }
      return [] if response.nil? || response == "" || (response.is_a?(Array) && response.empty?)
      return [] if designated_provider_error_reply?(response)

      mapping.parse_many(response)
    end

    # True when this reply must not be parsed. Clients hand back a Reply or
    # Reply::Text that has already replaced invalid bytes, so altered? fails
    # the read even though the text is valid UTF-8. Otherwise each line
    # parse_many would parse — an Array element as given, or a String split
    # on /\r?\n/ — fails the read when a duplicate force-encoded to UTF-8 is
    # not valid, or when, after leading spaces and C0 controls are stripped,
    # a C0 control or U+FFFD remains, or DataMapper.error_row? matches. The
    # split is binary so an invalid sequence does not raise, and the reply is
    # not mutated. A lone CR is not a line break. $C(30) and $C(31) are C0
    # controls: a leading run is framing, and one left in the line fails the
    # read, so an error row they separate is still rejected.
    def designated_provider_error_reply?(response)
      return true if Reply.altered?(response)

      lines = response.is_a?(Array) ? response : response.b.split(/\r?\n/n)
      lines.any? do |line|
        next false unless line.is_a?(String)

        utf8 = line.dup.force_encoding(Encoding::UTF_8)
        next true unless utf8.valid_encoding?

        stripped = utf8.sub(/\A[ \x00-\x1F]+/, "")
        stripped.match?(/[\x00-\x1F\uFFFD]/) || DataMapper.error_row?(stripped)
      end
    end

    # LISTALL^ORWPT pages with $ORDER, which answers the name AFTER the text it
    # is given, so the exact name sent as-is is the one name the page leaves
    # out. The from-text is therefore the string just before the text in
    # collation: its last character stepped back one, then "~" (above every
    # character a name holds). CPRS's patient selector sends the same form.
    def page_start(text)
      return text if text.empty?

      "#{text[0...-1]}#{text[-1].ord.pred.chr(text.encoding)}~"
    end

    # External (display) value of one field from a DdrFileman.gets_entry
    # reply; empty-on-file → nil.
    def external(fields, field_number)
      value = fields[field_number] && fields[field_number][:external]
      value.nil? || value.empty? ? nil : value
    end

    # Internal value of a pointer field as a positive IEN, or nil when it
    # is empty or not a positive whole number.
    def internal_ien(fields, field_number)
      value = fields[field_number] && fields[field_number][:internal]
      value.to_s.match?(/\A[1-9]\d*\z/) ? value.to_i : nil
    end
  end
end
