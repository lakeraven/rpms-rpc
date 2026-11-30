# frozen_string_literal: true

require "date"
require_relative "../shape"
require_relative "../mappings"
require_relative "../fileman_date_parser"

module RpmsRpc
  # The e-prescribing refill queue: the renewal and change requests pharmacies
  # send a site's prescribers, filed in APSP REFILL REQUESTS (#9009033.91,
  # ^APSPRREQ), read the way VueCentric's refill request component reads them
  # (rpms-rpc#959).
  # Underlying RPCs, each registered in CIAV VUECENTRIC only (ADR 0011): APSPESG
  # GETLIST, APSPESG GETREC, APSPESG QUEVWCNT, APSPESG1 DETAIL and APSPES2
  # RREQSTAT.
  #
  # The queue is the site's: it lists every patient's requests, as the
  # component does, and a request is read by its own IEN.
  #
  # A failed call is never an empty queue: an M error, a refusal, a timeout or
  # a dropped connection raises the client's typed error (Client::RpcMError,
  # Client::RpcRefusedError, Client::RpcTimeoutError, Client::ConnectionError),
  # and a reply that does not read the way the routine writes it raises
  # Client::RpcError. An IEN that is not a positive integer sends nothing.
  module RefillRequest
    extend self
    extend Shape::Declarable

    # The .03 STATUS set of codes, as #9009033.91's data dictionary on the
    # build lists them.
    STATUSES = {
      0 => "TO BE PROCESSED", 1 => "PROCESSING", 2 => "PROCESSED - ACCEPTED", 3 => "PROCESSED - DENIED",
      4 => "MAPPING - INCOMPLETE", 5 => "TO BE MAPPED", 6 => "MAPPING - COMPLETE", 8 => "DUPLICATE", 9 => "ERROR"
    }.freeze

    # The statuses GETLIST lists when it is given none ("01456"): every
    # request not yet processed.
    UNPROCESSED = [ 0, 1, 4, 5, 6 ].freeze

    # The .12 REQUEST TYPE set of codes.
    REQUEST_TYPES = { "R" => :renewal, "C" => :change }.freeze

    # The requests in +statuses+ (STATUSES codes) of +types+ (:renewal,
    # :change), oldest IEN first: APSPESG GETLIST (GETLIST^APSPESG). With no
    # dates it walks the status index and lists every such request. With
    # +from+ or +to+ (a Date or Time; only the day is sent) it walks the
    # message date index instead, from +from+ (90 days before today when nil)
    # through the end of +to+ (today when nil). Requests of no type are listed
    # whatever +types+ says (TYPE^APSPESG).
    #
    #   queue(statuses: UNPROCESSED, types: [:renewal], from: nil, to: nil)
    #   => [{ ien:, message_id:, status: { code:, name: }, request_type:, change_type:, received_at:,
    #         patient: { dfn:, name: }, patient_name:, patient_birth_date:, patient_sex:, patient_phone:,
    #         provider: { duz:, name: }, location: { ien:, name: },
    #         pharmacy: { ien:, name:, phone:, fax:, address: }, medication: { orderable_item_ien:, name: },
    #         sig:, order_summary:, patient_instructions:, items_matched:, match_notes: [..],
    #         denied: { at:, by:, reason: }, order_ien:, prescription: { ien:, order_ien:, dfn: } }]
    #
    # Each row is GETITM^APSPESG's, in its order: IEN ^ MESSAGE ID;image ^
    # DFN;NAME;DOB;SEX (from the message when the patient is not mapped) ^
    # ORDERABLE ITEM;drug named in the message ^ MESSAGE DATE/TIME;external ^
    # PHARMACY;name ^ phone;fax ^ PATIENT ^ PROVIDER ^ HOSPITAL LOCATION ^ SIG ^
    # patient phone from the message ^ pharmacy address ^ denied at;external ^
    # denied by ^ DENIAL REASON ^ ITEMS MATCHED ^ order summary ^ PATIENT
    # INSTRUCTIONS (4.1, which the routine calls notes to pharmacist) ^ match
    # notes ^ REQUEST TYPE ^ RXCHANGE TYPE ^ patient name ^ STATUS ^ OERR ORDER
    # ^ RX TO RENEW;placer order;patient. A pointer piece left empty is nil;
    # the time-of-day the request arrived is kept. The last-updated window
    # (TCHK 2, the denied list) is not wrapped.
    def queue(statuses: UNPROCESSED, types: [ :renewal ], from: nil, to: nil)
      filter = status_filter(statuses)
      rtype = type_filter(types)
      params = if from.nil? && to.nil?
        [ filter, "0", "0", "0", rtype ]
      else
        [ filter, "1", queue_day(from), queue_day(to), rtype ]
      end
      DataMapper.refill_queue.lines!(*params).map { |line| queue_row(line) }
    end
    shape :queue, resource: "refill-requests", verb: "GET", path: "/refill-requests/queue"

    # The request's .03 STATUS, { code:, name: }: APSPES2 RREQSTAT
    # (RREQSTAT^APSPES2A) with no status to compare. nil for a request not on
    # file (the routine answers its empty status piece). +name+ is nil for a
    # code the set does not list.
    def status(ien)
      return nil unless positive_id?(ien)

      lines = DataMapper.refill_status.lines!(ien.to_s)
      return nil if lines.empty?

      code = lines.first
      unless lines.size == 1 && code.match?(/\A\d+\z/)
        raise Client::RpcError, RpmsRpc.sanitize_error("APSPES2 RREQSTAT answered #{lines.size} line(s), not one status code")
      end

      status_of(code)
    end
    shape :status, resource: "refill-requests", verb: "GET", path: "/refill-requests/{ien}/status"

    # What the request was mapped to, from its file entry: APSPESG GETREC
    # (GETREC^APSPESG). The orderable item (1.1), QUANTITY (1.4), DAYS SUPPLY
    # (1.5), the drug the message named, and the MEDICATION INSTRUCTIONS (2)
    # and SIG1 (3) lines, as filed. nil for a request not on file: GETREC
    # answers an empty row for one, so the request's status is read first
    # (APSPES2 RREQSTAT) and only that is sent.
    #
    #   mapping(ien)
    #   => { orderable_item: { ien:, name: }, quantity:, days_supply:, requested_drug:, instructions: [..], sig: [..] }
    def mapping(ien)
      return nil if status(ien).nil?

      lines = DataMapper.refill_mapping.lines!(ien.to_s)
      unless lines.first == "0" && lines.size >= 2
        raise Client::RpcError, RpmsRpc.sanitize_error("APSPESG GETREC answered no 0 header and record row")
      end

      mapping_reply(lines.drop(1))
    end
    shape :mapping, resource: "refill-requests", verb: "GET", path: "/refill-requests/{ien}/mapping"

    # The request as the component's detail pane shows it, the text
    # DISPHL7^APSPESG1 writes: what the pharmacy's message says (ordered and
    # dispensed), then what it was mapped to and the dosing. APSPESG1 DETAIL
    # (DETAIL^APSPESG1), sent with the IEN only: its FLG writes to the
    # device instead. The lines as sent, joined with "\n". nil for a request
    # not on file: DETAIL answers its blank template for one, so the request's
    # status is read first (APSPES2 RREQSTAT) and only that is sent.
    def detail(ien)
      return nil if status(ien).nil?

      text = DataMapper.refill_detail.fetch_text(ien.to_s)
      raise Client::RpcError, "APSPESG1 DETAIL answered nothing for a request on file" if text.nil?

      text
    end
    shape :detail, resource: "refill-requests", verb: "GET", path: "/refill-requests/{ien}"

    # How many requests wait for a prescriber to map them (status 4, MAPPING
    # - INCOMPLETE, or 5, TO BE MAPPED), across the site, and whether one of
    # them is the patient's: APSPESG QUEVWCNT (QUEVWCNT^APSPESG ->
    # QUECHECK^APSPESG3), what VueCentric's refill request event reads.
    # A DFN that is not a positive integer raises ArgumentError: the routine
    # would read the session's context patient instead.
    #
    #   queue_count(dfn) => { count:, patient_has_request: }
    def queue_count(dfn)
      raise ArgumentError, "a DFN is required" unless positive_id?(dfn)

      lines = DataMapper.refill_queue_count.lines!(dfn.to_s)
      count, flag = lines.size == 1 ? lines.first.match(/\A(\d+)\^([01])\z/)&.captures : nil
      raise Client::RpcError, RpmsRpc.sanitize_error("APSPESG QUEVWCNT answered no COUNT^FLAG") if count.nil?

      { count: count.to_i, patient_has_request: flag == "1" }
    end
    shape :queue_count, resource: "refill-requests", verb: "GET", path: "/patients/{dfn}/refill-requests/queue-count"

    private

    def status_filter(statuses)
      codes = Array(statuses)
      unless !codes.empty? && codes.all? { |code| STATUSES.key?(code) }
        raise ArgumentError, "statuses must be codes of #{STATUSES.keys.join(', ')} (got #{statuses.inspect})"
      end

      codes.uniq.join
    end

    def type_filter(types)
      wanted = Array(types)
      codes = wanted.map { |type| REQUEST_TYPES.key(type) }
      raise ArgumentError, "types must be :renewal and/or :change (got #{types.inspect})" if codes.empty? || codes.any?(&:nil?)

      codes.uniq.join
    end

    # A day of the message date window, as FileMan: "0" when not given, which
    # GETLIST reads as its default (90 days back, or today).
    def queue_day(value)
      case value
      when nil then "0"
      when Time, Date then FilemanDateParser.format_date(value)
      else raise ArgumentError, "from: and to: are a Date or a Time (got #{value.inspect})"
      end
    end

    QUEUE_PIECES = 26
    private_constant :QUEUE_PIECES

    def queue_row(line)
      p = line.split("^", -1)
      unless positive_id?(p[0]) && p.size >= QUEUE_PIECES
        raise Client::RpcError, RpmsRpc.sanitize_error("APSPESG GETLIST answered a row that is not IEN^... with #{QUEUE_PIECES} pieces")
      end

      patient = p[2].split(";", -1)
      pharmacy = pointer(p[5])
      phone, fax = p[6].split(";", -1)
      {
        ien: p[0].to_i, message_id: p[1].split(";").first.to_s, status: status_of(p[23]),
        request_type: REQUEST_TYPES[p[20]], change_type: presence(p[21]),
        received_at: fileman_time(p[4]),
        patient: pointer(p[7])&.then { |ptr| { dfn: ptr[:ien], name: ptr[:name] } },
        patient_name: presence(p[22]), patient_birth_date: slash_date(patient[2]), patient_sex: presence(patient[3]),
        patient_phone: presence(p[11].strip),
        provider: pointer(p[8])&.then { |ptr| { duz: ptr[:ien], name: ptr[:name] } },
        location: pointer(p[9]),
        pharmacy: pharmacy && pharmacy.merge(phone: presence(phone.to_s.strip), fax: presence(fax.to_s.strip), address: address(p[12])),
        medication: medication(p[3]),
        sig: presence(p[10]), order_summary: presence(p[17]), patient_instructions: presence(p[18]),
        items_matched: presence(p[16]), match_notes: p[19].split(";").reject(&:empty?),
        denied: denied(p[13], p[14], p[15]), order_ien: positive_id?(p[24]) ? p[24].to_i : nil,
        prescription: prescription(p[25])
      }
    end

    def mapping_reply(lines)
      row = lines.first.split("^", -1)
      oi = pointer(row[0].to_s)
      notes = lines.drop(1)
      bad = notes.reject { |line| line.start_with?("d~", "s~") }
      raise Client::RpcError, RpmsRpc.sanitize_error("APSPESG GETREC answered a line that is not d~ or s~") unless bad.empty?

      {
        orderable_item: oi, quantity: integer(row[1]), days_supply: integer(row[2]), requested_drug: presence(row[3]),
        instructions: notes.select { |l| l.start_with?("d~") }.map { |l| l.delete_prefix("d~") },
        sig: notes.select { |l| l.start_with?("s~") }.map { |l| l.delete_prefix("s~") }
      }
    end

    def status_of(code)
      raise Client::RpcError, "a refill request row carried no status code" unless code.to_s.match?(/\A\d+\z/)

      { code: code.to_i, name: STATUSES[code.to_i] }
    end

    # "IEN;NAME" as { ien:, name: }, nil when the IEN is empty.
    def pointer(piece)
      ien, name = piece.to_s.split(";", 2)
      return nil if ien.to_s.empty?
      raise Client::RpcError, "a refill request pointer piece is not IEN;NAME" unless positive_id?(ien)

      { ien: ien.to_i, name: presence(name.to_s) }
    end

    # "ORDERABLE ITEM;drug named in the message".
    def medication(piece)
      ien, name = piece.to_s.split(";", 2)
      { orderable_item_ien: positive_id?(ien) ? ien.to_i : nil, name: presence(name.to_s) }
    end

    def denied(at, by, reason)
      time = fileman_time(at)
      return nil if time.nil? && by.empty? && reason.empty?

      { at: time, by: presence(by), reason: presence(reason) }
    end

    # "RX TO RENEW;PLACER ORDER #;PATIENT" (#52 .01, 39.3, 2), nil when empty.
    def prescription(piece)
      ien, order, dfn = piece.to_s.split(";", -1)
      return nil unless positive_id?(ien)

      { ien: ien.to_i, order_ien: positive_id?(order) ? order.to_i : nil, dfn: positive_id?(dfn) ? dfn.to_i : nil }
    end

    # "INTERNAL;external" date/time piece, by its FileMan half.
    def fileman_time(piece) = FilemanDateParser.parse_datetime_or_date(piece.to_s.split(";").first.to_s)

    # PADDR^APSPESG1: "STREET CITY ,ST ZIP", which is only its punctuation
    # for a pharmacy with no address on file.
    def address(piece)
      text = piece.to_s.strip
      text.match?(/\A[\s,]*\z/) ? nil : text
    end

    def slash_date(piece)
      md = piece.to_s.match(%r{\A(\d{2})/(\d{2})/(\d{4})\z})
      md && Date.valid_date?(md[3].to_i, md[1].to_i, md[2].to_i) ? Date.new(md[3].to_i, md[1].to_i, md[2].to_i) : nil
    end

    def integer(piece) = piece.to_s.match?(/\A\d+\z/) ? piece.to_i : nil

    def positive_id?(value) = value.to_s.match?(/\A[1-9]\d*\z/)

    def presence(value) = value.to_s.empty? ? nil : value
  end
end
