# frozen_string_literal: true

require "bigdecimal"

require_relative "../client"
require_relative "../context_scope"
require_relative "../fileman_date_parser"
require_relative "../shape"
require_relative "ddr_fileman"

module RpmsRpc
  # Reads of the ER Visit System (AMER 3.0). AMER registers no RPC of its own
  # and its screens are roll-and-scroll, so the record is read through the
  # generic FileMan RPCs (DDR GETS ENTRY DATA) over its own file:
  #
  #   #9009080 ER VISIT (^AMERVSIT): one completed ER visit. Fields read:
  #     .01 ADMISSION TIMESTAMP, .02 PATIENT, .03 VISIT (the PCC visit, #9000010),
  #     .05 VISIT TYPE, .06 ED PROVIDER, .07 TRIAGE NURSE, .24 EMERGENCY SEVERITY
  #     INDEX, .25 MODE OF TRANSPORT, 1 PRESENTING COMPLAINT, 6.1 DISPOSITION,
  #     6.2 DEPARTURE TIME, 6.6 TRANSFER TO (NEW), 12.2 TRIAGE NURSE TIME.
  #     Visit type, mode, and disposition point to ER OPTIONS (#9009083).
  #
  # BEDD (the ED Dashboard) is not a read path: it registers no RPC, its value
  # is IRIS CSP pages, and its data lives in IRIS class globals (^BEDD.EDVISITD)
  # that a YottaDB build cannot hold (openrpms#687, openrpms#1254).
  module EmergencyRoom
    extend self
    extend Shape::Declarable

    CONTEXT = "CIAV VUECENTRIC"
    VISIT_FILE = "9009080"
    VISIT_FIELDS = ".01;.02;.03;.05;.06;.07;.24;.25;1;6.1;6.2;6.6;12.2"
    POSITIVE_IEN = /\A[1-9]\d*\z/

    # One ER visit of a patient, read back from #9009080:
    #   { ien:, dfn:, arrived_at:, pcc_visit_ien:, visit_type:, mode_of_transport:,
    #     presenting_complaint:, esi:, ed_provider:, triage_nurse:, triage_nurse_at:,
    #     disposition:, departed_at:, transfer_to: }
    # A pointer is { ien:, name: } or nil when blank; a time is a Time or nil;
    # esi is an Integer 1-5 or nil.
    #
    # nil when the build has no such visit (GETS^DIQ answers "[ERROR]") or the
    # visit belongs to another patient. Raises ArgumentError for an id that is
    # not a positive integer, and Client::RpcError when the read gives no reply
    # or a reply that is not GETS^DIQ's grammar: an error text is never data.
    def visit(dfn:, visit_ien:)
      patient = positive_id(dfn, "dfn")
      ien = positive_id(visit_ien, "visit_ien")

      read = ContextScope.scoped(RpmsRpc.client, CONTEXT) do
        DdrFileman.gets_entry(file: VISIT_FILE, iens: "#{ien},", fields: VISIT_FIELDS, flags: "IE")
      end
      raise Client::RpcError, "DDR GETS ENTRY DATA gave no reply for ##{VISIT_FILE}" if read.nil?
      raise Client::RpcError, "DDR GETS ENTRY DATA gave a malformed reply for ##{VISIT_FILE}" if read[:malformed] || read[:stray]

      # "[ERROR]" (no such entry) carries no fields, so it fails this check too.
      fields = read[:fields]
      return nil unless internal(fields, ".02") == patient

      {
        ien: ien.to_i,
        dfn: patient.to_i,
        arrived_at: time(fields, ".01"),
        pcc_visit_ien: integer(fields, ".03"),
        visit_type: pointer(fields, ".05"),
        mode_of_transport: pointer(fields, ".25"),
        presenting_complaint: text(fields, "1"),
        esi: integer(fields, ".24"),
        ed_provider: pointer(fields, ".06"),
        triage_nurse: pointer(fields, ".07"),
        triage_nurse_at: time(fields, "12.2"),
        disposition: pointer(fields, "6.1"),
        departed_at: time(fields, "6.2"),
        transfer_to: pointer(fields, "6.6")
      }
    end
    shape :visit, resource: "emergency-rooms", verb: "GET", path: "/patients/{dfn}/emergency-rooms/visits/{visit_ien}"

    # The ER visits admitted on a date, each as EmergencyRoom.visit reads it,
    # in admission order. On a date-type index LIST^DIC's PART walk stops at the
    # first value that does not start with PART, so one walk cannot reach both
    # kinds of B subscript. visits_on sends two DDR LISTER calls over the B
    # index (admission time), in this order:
    #
    #   1. the numbers, FROM = the previous calendar day as a 7-digit FileMan
    #      date and PART = the 7-digit FileMan date D: LIST^DIC starts after
    #      FROM, so PART alone would skip a .01 that is exactly D. The walk
    #      lists a date-only D, the times of D and D.24;
    #   2. the strings, FROM and PART = "D.": a .01 filed with trailing zeros
    #      in its fraction (e.g. 3261220.0110) is held by FileMan as a string
    #      subscript, which sorts after every number, so a non-canonical FROM
    #      starts the walk in the string region.
    #
    # Every row is validated first (see below). Rows whose .01 is a valid
    # FileMan date/time on another day are then dropped (no read for them), and
    # the rest of both walks is merged, deduplicated by ien and sorted by the
    # numeric value of .01 (a date-only D first), then by ien, so string
    # subscripts fall into admission order with the rest. Each row is then read
    # with visit, one read per visit. FileMan stores midnight as D.24, the end
    # of day D, so a midnight admission is listed under D (and read back by
    # visit as 00:00 of D+1).
    #
    # Each walk is asked for 500 rows and never paged: a MORE marker means the
    # list is not known whole, and the read fails closed.
    #
    # Raises ArgumentError unless date is a Date (a DateTime counts as its
    # date), or when the date or the previous day has no 7-digit FileMan form,
    # before any call. Raises Client::RpcError when either lister gives no
    # reply, an error, no data section or a MORE marker (the second call is not
    # sent if the first fails); when a listed admission time is not a FileMan
    # date/time, or a row's patient or ien is not a positive integer (checked
    # on every row before any is dropped or deduplicated); and when a listed
    # visit does not read back.
    def visits_on(date:)
      raise ArgumentError, "date must be a Date" unless date.is_a?(Date)

      day = FilemanDateParser.format_date(date.to_date)
      raise ArgumentError, "date has no 7-digit FileMan form" unless day.match?(/\A\d{7}\z/)

      before = FilemanDateParser.format_date(date.to_date - 1)
      raise ArgumentError, "the day before date has no 7-digit FileMan form" unless before.match?(/\A\d{7}\z/)

      numbers = list_admissions(date, from: before, part: day)
      strings = list_admissions(date, from: "#{day}.", part: "#{day}.")

      rows = (numbers + strings).map do |row|
        admitted = row[:pieces][0].to_s
        unless admission_time?(admitted)
          raise Client::RpcError, "DDR LISTER gave an admission time that is not a FileMan date/time: #{admitted.inspect}"
        end

        unless row[:pieces][1].to_s.match?(POSITIVE_IEN) && row[:ien].to_s.match?(POSITIVE_IEN)
          raise Client::RpcError, "DDR LISTER gave a visit whose patient or ien is not a positive integer"
        end

        [ admitted, row ]
      end

      kept = rows.select { |admitted, _| admitted[0, 7] == day }.uniq { |_, row| row[:ien].to_i }.map do |admitted, row|
        [ BigDecimal(admitted), row[:ien].to_i, row ]
      end

      kept.sort_by { |at, ien, _| [ at, ien ] }.map do |_, _, row|
        visit(dfn: row[:pieces][1], visit_ien: row[:ien]) ||
          raise(Client::RpcError, "ER VISIT #{row[:ien]} listed for #{date} did not read back")
      end
    end
    shape :visits_on, resource: "emergency-rooms", verb: "GET", path: "/emergency-rooms/visits"

    private

    # One DDR LISTER walk of the B index for a day (from: the previous day and
    # part: D for the numbers; from: and part: "D." for the string region); its
    # rows, or RpcError for no reply, an error, no data section or a MORE marker.
    def list_admissions(date, from:, part:)
      listed = ContextScope.scoped(RpmsRpc.client, CONTEXT) do
        DdrFileman.lister(file: VISIT_FILE, fields: ".01;.02", flags: "IP", max: 500, from: from, part: part, xref: "B")
      end
      raise Client::RpcError, "DDR LISTER gave no reply for ##{VISIT_FILE}" if listed.nil?
      raise Client::RpcError, "DDR LISTER could not list ##{VISIT_FILE}" if listed[:error] || !listed[:data]
      raise Client::RpcError, "DDR LISTER found more than 500 visits on #{date}" if listed[:more]

      listed[:entries]
    end

    def positive_id(value, name)
      id = value.to_s
      raise ArgumentError, "#{name} must be a positive integer" unless id.match?(POSITIVE_IEN)

      id
    end

    def internal(fields, field) = fields.dig(field, :internal).to_s

    def text(fields, field)
      value = internal(fields, field)
      value.empty? ? nil : value
    end

    def integer(fields, field) = text(fields, field)&.to_i

    def pointer(fields, field)
      ien = integer(fields, field)
      ien && { ien: ien, name: fields.dig(field, :external).to_s }
    end

    def time(fields, field)
      value = text(fields, field)
      return nil unless value
      return FilemanDateParser.parse_datetime(value) unless value.end_with?(".24")

      # D.24 is midnight, the end of day D: 00:00:00 of the next day.
      date = FilemanDateParser.parse_date(value)
      date && Time.new(date.next_day.year, date.next_day.month, date.next_day.day)
    end

    # A 7-digit FileMan date with an optional fraction that is a valid time or
    # exactly .24 (midnight).
    def admission_time?(value)
      return false unless value.match?(/\A\d{7}(\.\d+)?\z/)
      return !FilemanDateParser.parse_date(value).nil? if !value.include?(".") || value.end_with?(".24")

      !FilemanDateParser.parse_datetime(value).nil?
    end
  end
end
