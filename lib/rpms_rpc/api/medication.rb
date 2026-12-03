# frozen_string_literal: true

require_relative "../shape"
require_relative "../fileman_date_parser"
require_relative "../mappings"

module RpmsRpc
  module Medication
    extend self
    extend Shape::Declarable

    # Condensed medication list. Underlying RPC: ORQQPS LIST — verified
    # row shape ID^NAME^STOP_DATE^ROUTE^SCHEDULE^REFILLS (LIST^ORQQPS:
    # ORQQPS.m:4-55; see the :medication_list mapping). "No medications"
    # comes back as the sentinel row "^No medications found."
    # (ORQQPS.m:53) — no id, so it is dropped rather than surfaced as a
    # phantom medication. Invalid DFNs short-circuit to [] without
    # dispatching an RPC.
    #
    # Formals: LIST(ORY,ORPT,ORSTRTDT,ORSTOPDT) (ORQQPS.m:4). Both dates go
    # over the wire, empty: the routine hands them straight to
    # OCL^PSOORRL, which reads $G(BDT)/$G(EDT) and starts the list 120 days
    # back when the start is empty (PSOORRL.m:13-15). A frame with only the
    # DFN left ORSTRTDT undefined and the call died in M (#259).
    def for_patient(dfn)
      return [] if dfn.nil? || dfn.to_s.strip.empty? || dfn.to_i <= 0

      DataMapper.medication_list.fetch_many(dfn.to_s, "", "").reject { |r| r[:id].to_s.empty? }
    end
    shape :for_patient, resource: "medications", verb: "GET", path: "/patients/{dfn}/medications"

    # Active inpatient and outpatient medications, one record per "~" header.
    # Underlying RPC: ORWPS ACTIVE (ACTIVE^ORWPS, ORWPS.m:17-51; see the
    # :medication_active mapping). Status is piece 9 of the OCL node for
    # every row type, read as sent — a discontinued prescription whose
    # expiration is still in the future stays DISCONTINUED, and an empty
    # status piece stays nil. :instructions and :comments are each an Array
    # of logical lines. The first line of a channel, or a line starting with
    # "\", begins a new logical line (the "\" is dropped). A continuation
    # that begins with whitespace is appended as sent; one that does not is
    # joined to the previous logical line with a single space. Each logical
    # line is then stripped. A "t" prefix is removed from comment lines
    # before that reassembly. A non-VA row carries no date: piece 4 is the
    # CPRS start date and can belong to another drug (ORWPS.m:25, :44,
    # :116-118), so :stop_date is nil and there is no :start_date key.
    # Invalid DFNs short-circuit to [] without dispatching an RPC. This does
    # not replace for_patient.
    #
    # Formals: ACTIVE(LST,DFN) (ORWPS.m:17). LST is the return array the
    # broker supplies; only DFN goes over the wire (broker_8994:
    # ORWPS ACTIVE^ACTIVE^ORWPS^2).
    def active_for_patient(dfn)
      return [] if dfn.nil? || dfn.to_s.strip.empty? || dfn.to_i <= 0

      text = DataMapper.medication_active.fetch_text(dfn.to_s)
      return [] if text.nil? || text.empty?

      parse_active(text)
    end
    shape :active_for_patient, resource: "medications", verb: "GET", path: "/patients/{dfn}/medications/active"

    # The patient's medication profile over the last +days+ (default 365),
    # as VueCentric's medication component lists it, with the IHS fields
    # ORWPS ACTIVE does not carry. Underlying RPC: BEHORXFN GETRXS
    # (GETRXS^BEHORXFN): OCL^PSOORRL from today minus DAYS, one "~" header
    # per medication, then its instruction lines and "t" comment lines.
    #
    #   profile(dfn, days: 365)
    #   => [{ order_id:, type:, name:, status:, stop_date:, order_ien:, last_filled:, days_supply:,
    #         quantity:, refills_remaining:, start_date:, prescription_number:, ndc:, rxnorm:,
    #         indication:, instructions: [], comments: [] }, ...]
    #
    # The header is "~"TYPE (OP, UD, IV or NV) ^ the twelve OCL pieces ^
    # CHRONIC ^ START ^ RX # ^ PROVIDER ^ REASON ^ DEA ^ LOCATION ^
    # INDICATION ^ DAW ^ NON-VA ^ NDC ^ RXNORM ^ ... (BEHORXFN GETRXS,
    # ADDOUT). Status is OCL piece 9 as sent (a held order reads
    # "ACTIVE/SEE DETAILS"), stop_date piece 4 except for a non-VA row.
    # Instructions and comments are grouped as for {active_for_patient}.
    def profile(dfn, days: 365)
      return [] unless dfn.to_s.match?(/\A[1-9]\d*\z/) && days.to_s.match?(/\A[1-9]\d*\z/)

      lines = DataMapper.medication_profile.lines!(dfn.to_s, days.to_s)
      raise Client::RpcError, "BEHORXFN GETRXS answered #{lines.first.inspect} before any medication" if lines.first && !lines.first.start_with?("~")

      parse_active(lines.join("\n")).zip(lines.select { |line| line.start_with?("~") }).map do |row, header|
        row.merge(profile_fields(header.delete_prefix("~").split("^", -1)))
      end
    end
    shape :profile, resource: "medications", verb: "GET", path: "/patients/{dfn}/medications/profile"

    # The kind of a BEHORXCV LIST row, by the end of its id: R;O a
    # prescription (#52), P;O a pending outpatient order (#52.41), N;O a
    # non-VA medication (OCL^PSOORRL, PSOORRL.m:21, :42, :122), ;I an
    # inpatient order (OCL^PSJORRE), ;E an outside medication on a
    # historical visit (V MEDICATION, BEHORXCV.m:15-20).
    COVER_SHEET_KINDS = { "R;O" => :prescription, "P;O" => :pending, "N;O" => :non_va, ";I" => :inpatient, ";E" => :outside }.freeze

    # The patient's medications as VueCentric's Cover Sheet lists them:
    # BEHORXCV LIST (LIST^BEHORXCV), in CIAV VUECENTRIC.
    #
    #   cover_sheet(dfn)
    #     => [{ order_id:, kind:, name:, status:, stop_date:, refills_remaining:,
    #           order_ien:, last_filled:, days_supply:, quantity:, start_date:,
    #           renewal: }, ...]
    #
    # OCL^PSOORRL's rows over its default range (the last 120 days), as
    # ORWPS ACTIVE reads them, then each V MEDICATION of the patient on a
    # historical visit with no prescription of its own (BEHORXCV.m:6-20). A
    # row (PSOORRL.m:21-25) is the id, the drug, the stop date (4), refills
    # remaining (5), the ORDER (#100) IEN (8), the status (9; a held one
    # reads "ACTIVE/SEE DETAILS", patch 033006), last filled (10), days
    # supply (11), quantity (12), and the issue date (15): an inpatient
    # order's START DATE (#100, piece 7), an outside medication's visit
    # date. renewal is a pending order's renewal flag (14). kind is
    # COVER_SHEET_KINDS', nil for an id of another shape. A blank piece is
    # nil. [] for none, and for an id that is not a positive integer, with
    # nothing sent.
    def cover_sheet(dfn)
      return [] unless dfn.to_s.match?(/\A[1-9]\d*\z/)

      DataMapper.medication_cover_sheet.lines!(dfn.to_s).map do |line|
        pieces = line.split("^", -1)
        value = ->(i) { pieces[i].to_s.strip.empty? ? nil : pieces[i].strip }
        id = pieces[0].to_s
        { order_id: id, kind: COVER_SHEET_KINDS.find { |suffix, _| id.end_with?(suffix) }&.last, name: value[1],
          status: value[8], stop_date: FilemanDateParser.parse_date(pieces[3].to_s), refills_remaining: value[4],
          order_ien: value[7]&.to_i, last_filled: FilemanDateParser.parse_date(pieces[9].to_s), days_supply: value[10],
          quantity: value[11], start_date: FilemanDateParser.parse_date(pieces[14].to_s), renewal: pieces[13] == "1" }
      end
    end
    shape :cover_sheet, resource: "medications", verb: "GET", path: "/patients/{dfn}/medications/cover-sheet"

    # A medication's id as ORQQPS LIST gives it, piece 1 of a row: the
    # order or prescription number, a kind letter, ";", and O (outpatient)
    # or I (inpatient). PSOORRL writes "<IFN>R;O", "<IFN>P;O" and
    # "<IFN>N;O" (PSOORRL.m:21, :42, :122); OEL^PSOORRL sends ";I" to
    # inpatient pharmacy (PSOORRL.m:53).
    MEDICATION_ID = /\A\d+[A-Z]*;[A-Z]\z/

    # The start date find lists a patient's medications from: FileMan date 1,
    # before any record, so the list is the patient's whole history.
    HISTORY_START = "1"

    # Detail text for one medication on a patient's list. Underlying RPCs:
    # ORQQPS LIST, then ORQQPS DETAIL. Formals: DETAIL(ORY,ORPT,ORMED)
    # (ORQQPS.m:56): the patient, then the medication's id from ORQQPS LIST
    # (see {MEDICATION_ID}); both go over the wire. A frame with the id alone
    # left ORMED undefined and the call died in M (#678).
    #
    # DETAIL does not check that the id is the patient's: OEL^PSOORRL reads
    # ^PSRX(IFN) by the id alone (PSOORRL.m:52-58), so DETAIL for one patient
    # and another patient's prescription answers that prescription (seen live
    # on bcer-9.0-20261119-f67498c-ydb, rpms-rpc#837). So find first lists the
    # patient's medications over their whole history (ORQQPS LIST from
    # FileMan date 1: OCL^PSOORRL starts 120 days back, and inpatient today,
    # only when the start is empty) and sends DETAIL only for an id on that
    # list. nil for an id the patient's list does not give, with only the list
    # sent; nil, with nothing sent, for a DFN that is not a positive integer
    # or a medication id not of that shape. An id on the list whose detail the
    # build cannot find answers DETAIL's "No detailed information found."
    # (ORQQPS.m:63), returned as the text it is.
    def find(dfn, medication_id)
      return nil unless dfn.to_s.match?(/\A[1-9]\d*\z/) && medication_id.to_s.match?(MEDICATION_ID)
      return nil unless DataMapper.medication_list.fetch_many(dfn.to_s, HISTORY_START, "").any? { |row| row[:id] == medication_id.to_s }

      DataMapper.medication_detail.fetch_text(dfn.to_s, medication_id.to_s)
    end
    shape :find, resource: "medications", verb: "GET", path: "/patients/{dfn}/medications/{medication_id}"

    # The pharmacy's package types for a schedule check.
    SCHEDULE_SETTINGS = { inpatient: "I", outpatient: "O" }.freeze

    # Whether the pharmacy accepts a medication schedule ("Q2H", "DAILY"):
    # ORWDPS32 VALSCH (VALSCH^ORWDPS33), in OR CPRS GUI CHART. An inpatient
    # schedule must be an ADMINISTRATION SCHEDULE (#51.1); an outpatient one
    # may be free text. nil when the pharmacy cannot say (the routine's -1).
    def valid_schedule?(schedule, setting: :inpatient)
      code = SCHEDULE_SETTINGS.fetch(setting) { raise ArgumentError, "setting must be :inpatient or :outpatient, not #{setting.inspect}" }
      return false if schedule.to_s.strip.empty?

      raw = DataMapper.medication_valid_schedule.fetch_scalar(schedule.to_s, code).to_s
      return nil if raw == "-1"

      check_flag!("ORWDPS32 VALSCH", raw)
    end
    shape :valid_schedule?, resource: "medications", verb: "GET", path: "/medications/valid-schedule"

    # Whether a dispense quantity is one the pharmacy takes: ORWDPS32 VALQTY
    # (VALQTY^ORWDPS33), in OR CPRS GUI CHART: a positive number of at most 8
    # digits and 3 decimals.
    def valid_quantity?(quantity)
      return false if quantity.to_s.strip.empty?

      check_flag!("ORWDPS32 VALQTY", DataMapper.medication_valid_quantity.fetch_scalar(quantity.to_s))
    end
    shape :valid_quantity?, resource: "medications", verb: "GET", path: "/medications/valid-quantity"

    # Whether a provider may write medication orders: ORWDPS32 AUTH
    # (AUTH^ORWDPS32), in OR CPRS GUI CHART. { authorized: true, reason: nil }
    # for the routine's 0, else false with its reason. Anything else raises
    # Client::RpcError.
    def prescriber_authorization(provider_duz)
      return nil unless positive_integer?(provider_duz)

      raw = DataMapper.medication_prescriber_authorization.fetch_scalar(provider_duz.to_s).to_s
      return { authorized: true, reason: nil } if raw == "0"

      flag, reason = raw.split("^", 2)
      raise Client::RpcError, RpmsRpc.sanitize_error("ORWDPS32 AUTH answered #{raw.inspect}, neither 0 nor 1^reason") unless flag == "1"

      { authorized: false, reason: reason.to_s.strip.empty? ? nil : reason.strip }
    end
    shape :prescriber_authorization, resource: "medications", verb: "GET", path: "/medications/prescriber-authorization"

    # The messages a DRUG (#50) entry carries for the person ordering it, as
    # the medication dialog shows them under a dispense drug: ORWDPS32
    # DRUGMSG (DRUGMSG^ORWDPS33 -> $$ENDCM^PSJORUTL), in OR CPRS GUI CHART.
    #
    #   drug_message(drug_ien) => { message:, special_handling: }
    #
    # +message+ is the drug's MESSAGE (101) and +special_handling+ its
    # SPECIAL HANDLING (205), each nil when the drug has none, as it has for a
    # drug not on file. PSJORUTL documents the second piece as the quantity
    # dispense message; it reads node 5 piece 1, which the release's DD names
    # SPECIAL HANDLING. nil, with nothing sent, for an IEN that is not a
    # positive integer. A reply that is not two ^-pieces raises
    # Client::RpcError.
    def drug_message(drug_ien)
      return nil unless positive_integer?(drug_ien)

      raw = DataMapper.medication_drug_message.fetch_scalar(drug_ien.to_s).to_s
      raise Client::RpcError, RpmsRpc.sanitize_error("ORWDPS32 DRUGMSG answered #{raw.inspect}, not MESSAGE^SPECIAL HANDLING") unless raw.count("^") == 1

      message, handling = raw.split("^", -1).map { |piece| piece.strip.empty? ? nil : piece.strip }
      { message: message, special_handling: handling }
    end
    shape :drug_message, resource: "medications", verb: "GET", path: "/medications/drugs/{drug_ien}/message"

    # Whether the DEA check fails for a provider ordering an orderable item
    # (#101.43): ORWDPS1 FAILDEA (FAILDEA^ORWDPS1), in OR CPRS GUI CHART.
    # +setting+ is the package type, :outpatient or :inpatient.
    def dea_check_fails?(orderable_ien, provider_duz, setting: :outpatient)
      code = SCHEDULE_SETTINGS.fetch(setting) { raise ArgumentError, "setting must be :inpatient or :outpatient, not #{setting.inspect}" }
      return false unless positive_integer?(orderable_ien) && positive_integer?(provider_duz)

      check_flag!("ORWDPS1 FAILDEA", DataMapper.medication_dea_check.fetch_scalar(orderable_ien.to_s, provider_duz.to_s, code))
    end
    shape :dea_check_fails?, resource: "medications", verb: "GET", path: "/medications/orderables/{orderable_ien}/dea-check-fails"

    # The most refills a prescription may carry: ORWDPS2 MAXREF (MAXREF^ORWDPS2
    # -> MAX^PSOSIGDS), in OR CPRS GUI CHART, for the patient, the dispense
    # drug (#50), the days supply and the orderable item (#101.43);
    # +discharge+ for a discharge prescription. nil when the pharmacy names
    # no maximum.
    def max_refills(dfn, drug_ien:, days_supply:, orderable_ien:, discharge: false)
      return nil unless [ dfn, drug_ien, days_supply, orderable_ien ].all? { |v| positive_integer?(v) }

      raw = DataMapper.medication_max_refills.fetch_scalar(dfn.to_s, drug_ien.to_s, days_supply.to_s, orderable_ien.to_s, discharge ? "1" : "0").to_s
      return nil if raw.empty?
      raise Client::RpcError, RpmsRpc.sanitize_error("ORWDPS2 MAXREF answered #{raw.inspect}, not a count") unless raw.match?(/\A\d+\z/)

      raw.to_i
    end
    shape :max_refills, resource: "medications", verb: "GET", path: "/patients/{dfn}/medications/drugs/{drug_ien}/orderables/{orderable_ien}/max-refills"

    # The administration schedules the medication dialog offers:
    # ORWDPS1 SCHALL (SCHALL^ORWDPS1 -> SCHED^PSS51P1), in OR CPRS GUI CHART,
    # [{ name:, expansion:, type: }] from ADMINISTRATION SCHEDULE (#51.1) for
    # the location's ward (none: every ward). The client sends the patient,
    # which the routine does not read.
    def schedules(dfn, location_ien: nil)
      return [] unless positive_integer?(dfn)
      return [] unless location_ien.nil? || positive_integer?(location_ien)

      DataMapper.medication_schedules.fetch_many!(dfn.to_s, (location_ien || 0).to_s)
    end
    shape :schedules, resource: "medications", verb: "GET", path: "/patients/{dfn}/medications/schedules"

    # The days supply the pharmacy suggests for a prescription's doses:
    # ORWDPS1 DFLTSPLY (DFLTSPLY^ORWDPS1 -> DSUP^PSOSIGDS), in OR CPRS GUI
    # CHART, for the patient, the dispense drug (#50) and the orderable item
    # (#101.43). +doses+ are the sig's doses in order, each { units:,
    # schedule: } ("1", "Q2H"). nil when the pharmacy suggests none.
    #
    #   default_days_supply(99902, drug_ien: 32, orderable_ien: 1521, doses: [{ units: "1", schedule: "Q2H" }]) => 30
    def default_days_supply(dfn, drug_ien:, orderable_ien:, doses:)
      return nil unless [ dfn, drug_ien, orderable_ien ].all? { |v| positive_integer?(v) }

      units, schedules = dose_pieces(doses)
      return nil unless units

      raw = DataMapper.medication_default_days_supply.fetch_scalar(units, schedules, dfn.to_s, drug_ien.to_s, orderable_ien.to_s).to_s
      return nil if raw.empty?
      raise Client::RpcError, RpmsRpc.sanitize_error("ORWDPS1 DFLTSPLY answered #{raw.inspect}, not a number of days") unless raw.match?(/\A\d+\z/)

      raw.to_i
    end
    shape :default_days_supply, resource: "medications", verb: "GET", path: "/patients/{dfn}/medications/drugs/{drug_ien}/orderables/{orderable_ien}/default-days-supply"

    # The quantity to dispense for a days supply of a prescription's doses:
    # ORWDPS2 DAY2QTY (DAY2QTY^ORWDPS2 -> QTYX^PSOSIG), in OR CPRS GUI CHART,
    # for the patient and the dispense drug (#50). +doses+ are the sig's
    # doses in order, each { units:, schedule: } ("1", "Q2H"), with an
    # optional +duration+ ("5 DAYS") and +conjunction+ ("AND", "THEN") to the
    # next. An Integer, or a Float for a part unit; nil when the pharmacy
    # cannot work it out.
    #
    #   quantity_for_days(99902, drug_ien: 32, days_supply: 30, doses: [{ units: "1", schedule: "Q2H" }]) => 360
    def quantity_for_days(dfn, drug_ien:, days_supply:, doses:)
      return nil unless [ dfn, drug_ien, days_supply ].all? { |v| positive_integer?(v) }

      units, schedules, durations = dose_pieces(doses)
      return nil unless units

      raw = DataMapper.medication_quantity_for_days.fetch_scalar(days_supply.to_s, units, schedules, durations, dfn.to_s, drug_ien.to_s).to_s
      return nil if raw.empty?
      raise Client::RpcError, RpmsRpc.sanitize_error("ORWDPS2 DAY2QTY answered #{raw.inspect}, not a quantity") unless raw.match?(/\A\d+(\.\d+)?\z|\A\.\d+\z/)

      raw.include?(".") ? Float(raw) : raw.to_i
    end
    shape :quantity_for_days, resource: "medications", verb: "GET", path: "/patients/{dfn}/medications/drugs/{drug_ien}/quantity"

    private

    # The doses as the dialog's ^-lists, each piece followed by ^: units,
    # schedules and DURATION~CONJUNCTION. nil when there is no dose or a
    # dose has no units or schedule, or a piece would break the list.
    def dose_pieces(doses)
      doses = Array(doses)
      return nil if doses.empty?

      fields = doses.map do |dose|
        dose = dose.to_h
        values = [ dose[:units], dose[:schedule], dose[:duration], dose[:conjunction] ].map { |v| v.to_s.strip }
        return nil if values[0, 2].any?(&:empty?) || values.any? { |v| v.match?(/[\^~]/) }

        values
      end
      [ fields.map { |f| "#{f[0]}^" }.join, fields.map { |f| "#{f[1]}^" }.join, fields.map { |f| "#{f[2]}~#{f[3]}^" }.join ]
    end

    # A 0-or-1 check as a boolean. Anything else raises Client::RpcError.
    def check_flag!(rpc, raw)
      text = raw.to_s
      raise Client::RpcError, RpmsRpc.sanitize_error("#{rpc} answered #{text.inspect}, neither 0 nor 1") unless %w[0 1].include?(text)

      text == "1"
    end

    def positive_integer?(value) = value.to_s.match?(/\A[1-9]\d*\z/)

    # "~"TYPE^FIELDS. TYPE occupies index 0, so OCL node piece N stays at
    # index N (status, node piece 9, is piece 10 of the header line).
    def parse_active(text)
      rows = []
      current = nil
      text.each_line do |raw|
        line = raw.chomp
        if line.start_with?("~")
          rows << finish_active(current) if current
          current = active_header(line)
        elsif current.nil?
          next
        elsif line.start_with?("t")
          append_logical_line(current[:comments], line.delete_prefix("t"))
        else
          append_logical_line(current[:instructions], line)
        end
      end
      rows << finish_active(current) if current
      rows
    end

    def active_header(line)
      pieces = line.delete_prefix("~").split("^", -1)
      status = pieces[9]
      type = pieces[0].to_s
      {
        order_id: pieces[1].to_s,
        type: type,
        name: pieces[2].to_s,
        status: status.nil? || status.empty? ? nil : status,
        stop_date: active_stop_date(type, pieces[4]),
        instructions: [],
        comments: []
      }
    end

    # Piece 4 is the stop/expiration for every row type except non-VA.
    # TMPBLD never sets it (PSOORRL.m:122-123); ORWPS fills it from NVSDT,
    # the CPRS start date, which is NEWed once and can be the previous
    # row's (ORWPS.m:25, :44, :116-118). An NV record carries no date.
    def active_stop_date(type, piece)
      return nil if type == "NV"

      FilemanDateParser.parse_date(piece)
    end

    def profile_fields(pieces)
      value = ->(i) { pieces[i].to_s.strip.empty? ? nil : pieces[i].strip }
      { order_ien: value[8]&.to_i, refills_remaining: value[5], last_filled: FilemanDateParser.parse_date(pieces[10].to_s),
        days_supply: value[11], quantity: value[12], start_date: FilemanDateParser.parse_date(pieces[14].to_s),
        prescription_number: value[15], indication: value[20], ndc: value[23], rxnorm: value[24] }
    end

    def finish_active(row)
      row[:instructions] = row[:instructions].map(&:strip)
      row[:comments] = row[:comments].map(&:strip)
      row
    end

    # The first line of a channel, or a line starting with "\", begins a
    # new logical line (the "\" is dropped). A continuation that begins
    # with whitespace is appended as sent — wrapped chunks keep their
    # leading space (ORWPS.m:66, :82, :109; PSOORRL.m:48). One that does
    # not is joined with a single space (non-VA reason lines are raw
    # word-processing text, ORWPS.m:48 via WPVAL^ORWDXR; a unit dose with
    # no dose or sig sends its route bare, ORWPS.m:64-66). Stripping
    # happens once the logical line is complete.
    def append_logical_line(lines, line)
      if lines.empty? || line.start_with?("\\")
        lines << line.delete_prefix("\\")
      elsif line.match?(/\A\s/)
        lines[-1] += line
      else
        lines[-1] += " #{line}"
      end
    end
  end
end
