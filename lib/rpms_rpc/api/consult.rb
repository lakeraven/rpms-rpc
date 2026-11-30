# frozen_string_literal: true

require_relative "../shape"
require_relative "../mappings"
require_relative "../fileman_date_parser"

module RpmsRpc
  # A patient's consult and procedure requests (REQUEST/CONSULTATION, #123),
  # read the way the Consults tab reads them.
  # Underlying RPCs: ORQQCN LIST (LIST^ORQQCN), ORQQCN GET CONSULT
  # (GETCSLT^ORQQCN1) and ORQQCN CANEDIT (CANEDIT^ORQQCN1), and the consult
  # dialog's reads: ORQQCN DETAIL (DETAIL^ORQQCN), ORQQCN SVC W/SYNONYMS
  # (SVCSYN^ORQQCN2), ORQQCN PROVDX (PROVDX^ORQQCN2), ORQQCN2 GET
  # PREREQUISITE (PREREQ^ORQQCN2) and ORQQCN UNRESOLVED (UNRSLVD^ORQQCN2).
  module Consult
    extend self
    extend Shape::Declarable

    CONSULT_ROW = /\A[1-9]\d*\^/
    # END^GMRCSLM1 writes this line when the patient has no request in the
    # range asked (GMRCSLM1.m:93), then a "Between Dates:" and a "With
    # Status:" line when those were asked (:94-95).
    NONE_ON_FILE = "< PATIENT DOES NOT HAVE ANY CONSULTS/REQUESTS"
    TYPE_BY_CODE = { "C" => :consult, "P" => :procedure, "M" => :clinical_procedure,
                     "I" => :interfacility_consult, "R" => :interfacility_procedure }.freeze

    # The patient's requests, newest first as GMRC files them.
    #
    #   for_patient(dfn, start_date: nil, end_date: nil, service_ien: nil, status_iens: nil)
    #   => [{ ien:, requested_at:, status:, service:, kind:, significant_findings:,
    #         title:, order_ien:, type: }, ...]
    #
    # From OER^GMRCSLM1 with GMRCOER=2 (GMRCSLM1.m:76-90): status is the
    # ORDER STATUS (#100.01) abbreviation, service the TO SERVICE (#123.5)
    # name (a grouper service in <angle brackets>), kind "Consult" or the
    # procedure name, title the order text the routine builds, type from
    # piece 9 (:consult, :procedure, :clinical_procedure, and the two
    # interfacility kinds). start_date/end_date narrow the request date
    # (both or neither); service_ien is a #123.5 IEN (blank is ALL SERVICES,
    # GMRCSLM1.m:115); status_iens a list of #100.01 IENs. [] when the
    # patient has none; a -N^text reply, or a line off this layout,
    # raises Client::RpcError.
    def for_patient(dfn, start_date: nil, end_date: nil, service_ien: nil, status_iens: nil)
      return [] unless positive_id?(dfn)

      statuses = Array(status_iens).map(&:to_s)
      return [] unless statuses.all? { |s| positive_id?(s) } && (service_ien.nil? || positive_id?(service_ien))

      lines = DataMapper.consult_list.lines!(dfn.to_s, fileman(start_date), fileman(end_date),
                                             service_ien.to_s, statuses.join(","))
      rows = lines.select { |line| line.match?(CONSULT_ROW) }
      return rows.map { |line| list_row(line.split("^", -1)) } unless rows.empty?
      return [] if lines.empty? || lines.first.lstrip.start_with?(NONE_ON_FILE)

      raise Client::RpcError, RpmsRpc.sanitize_error("ORQQCN LIST answered #{lines.first.inspect}, not a consult row")
    end
    shape :for_patient, resource: "consults", verb: "GET", path: "/patients/{dfn}/consults"

    # One of the patient's requests: its #123 zero node by field, and the
    # results linked to it (TIU notes, and medicine results when the build
    # carries them).
    #
    #   find(dfn, consult_ien) => { ien:, entered_at:, patient_dfn:, order_ien:, patient_location_ien:,
    #                               to_service_ien:, from_location_ien:, requested_at:, procedure:,
    #                               urgency_ien:, place_ien:, attention_duz:, status_ien:,
    #                               last_action_ien:, sending_provider_duz:, sending_provider:,
    #                               request_type:, service_rendered:, significant_findings:, results: [] }
    #
    # GETCSLT^ORQQCN1 (ORQQCN1.m:63-90): line 0 is the zero node (DOCLIST^
    # GMRCGUIB, piece 20 cleared) with piece 14 rewritten "DUZ;NAME"; each
    # following line is a linked result, a TIU note as IEN^RESOLVE^TIUSRVLO
    # text with piece 14 "1", a medicine result as sent with piece 14 "2".
    # Values are internal: pointers stay IENs, procedure the variable
    # pointer as filed.
    #
    # ORQQCN GET CONSULT reads the request by its IEN alone, so find binds
    # the read to the patient, as Medication.find does (rpms-rpc#837,
    # rpms-rpc#919): it lists the patient's requests first (ORQQCN LIST with
    # no dates, service or status, which is every one, GMRCSLM1.m:114-115)
    # and sends ORQQCN GET CONSULT only for an IEN on that list. nil for an
    # IEN the list does not give, with only the list sent; nil, with nothing
    # sent, for a DFN or an IEN that is not a positive integer.
    def find(dfn, consult_ien)
      return nil unless positive_id?(dfn) && positive_id?(consult_ien)
      return nil unless for_patient(dfn).any? { |row| row[:ien] == consult_ien.to_i }

      mapping = DataMapper.consult_record
      client = RpmsRpc.client
      reply = mapping.in_context(client) { client.call_rpc(mapping.rpc_name, consult_ien.to_s, "") }
      lines = Array(reply.is_a?(String) ? reply.split(/\r\n|\r|\n/) : reply).map(&:to_s).reject(&:empty?)
      return nil if lines.empty? || lines.first.start_with?("-1^Invalid consult")
      raise Client::RpcError, RpmsRpc.sanitize_error("ORQQCN GET CONSULT refused: #{lines.first}") if DataMapper.error_row?(lines.first)

      record(consult_ien.to_i, lines.first.split("^", -1), lines.drop(1))
    end
    shape :find, resource: "consults", verb: "GET", path: "/patients/{dfn}/consults/{consult_ien}"

    # Whether one of the patient's cancelled requests may be edited and
    # resubmitted: $$EDRESOK^GMRCEDT2 (CANEDIT^ORQQCN1, ORQQCN1.m:117).
    # "1" answers { resubmittable: true, reason: nil }; "0^text" (an
    # interfacility request owned by the other site, a service no longer
    # orderable) answers false with the routine's reason. Anything else
    # raises Client::RpcError.
    #
    # ORQQCN CANEDIT takes the request's IEN alone, so resubmittable binds
    # it to the patient the way find does (rpms-rpc#919): it lists the
    # patient's requests first and sends ORQQCN CANEDIT only for an IEN on
    # that list. nil for an IEN the list does not give, with only the list
    # sent; nil, with nothing sent, for a DFN or an IEN that is not a
    # positive integer.
    def resubmittable(dfn, consult_ien)
      return nil unless positive_id?(dfn) && positive_id?(consult_ien)
      return nil unless for_patient(dfn).any? { |row| row[:ien] == consult_ien.to_i }

      raw = Array(DataMapper.consult_resubmittable.fetch_scalar(consult_ien.to_s)).first.to_s
      flag, reason = raw.split("^", 2)
      raise Client::RpcError, "ORQQCN CANEDIT answered #{raw.inspect}, neither 1 nor 0^reason" unless %w[0 1].include?(flag)

      { resubmittable: flag == "1", reason: reason.to_s.empty? ? nil : reason }
    end
    shape :resubmittable, resource: "consults", verb: "GET", path: "/patients/{dfn}/consults/{consult_ien}/resubmittable"

    # One of the patient's requests as the Consults tab shows it: ORQQCN
    # DETAIL (DETAIL^ORQQCN -> DT^GMRCSLM2), in OR CPRS GUI CHART, the
    # routine's text (the patient's status, the order, the reason, the
    # interfacility information, the activity log and the results), its
    # lines joined with "\n" as they came, blank ones included.
    #
    # ORQQCN DETAIL takes the request's IEN alone, so fetch_text binds it to the
    # patient the way find does (rpms-rpc#919): it lists the patient's
    # requests first and sends ORQQCN DETAIL only for an IEN on that list.
    # nil for an IEN the list does not give, with only the list sent; nil,
    # with nothing sent, for a DFN or an IEN that is not a positive integer.
    def fetch_text(dfn, consult_ien)
      return nil unless positive_id?(dfn) && positive_id?(consult_ien)
      return nil unless for_patient(dfn).any? { |row| row[:ien] == consult_ien.to_i }

      DataMapper.consult_detail.fetch_text(consult_ien.to_s)
    end
    shape :fetch_text, resource: "consults", verb: "GET", path: "/patients/{dfn}/consults/{consult_ien}/text"

    # SERVICE USAGE (#123.5, 2): blank is a service a request may go to.
    SERVICE_USAGE = { "" => nil, "1" => :grouper_only, "2" => :tracking_only, "9" => :disabled }.freeze
    SERVICE_PURPOSE = { display: "0", ordering: "1" }.freeze
    NO_SERVICES = "-1^No services found"

    # The REQUEST SERVICES (#123.5) a request can be sent to, as the consult
    # dialog's service tree lists them: ORQQCN SVC W/SYNONYMS (SVCSYN^ORQQCN2
    # -> GUI^GMRCASV1), in OR CPRS GUI CHART, from +start_ien+ (1 is ALL
    # SERVICES) down.
    #
    #   services(start_ien: 1, purpose: :ordering, synonyms: true)
    #   => [{ ien:, name:, parent_ien:, has_children:, usage:, synonym:, orderable_ien: }, ...]
    #
    # +purpose+ :ordering (forwarding or ordering) leaves out the services
    # the user may not send to; :display lists them all. +usage+ is
    # :grouper_only, :tracking_only, :disabled or nil. With +synonyms+ each
    # service's synonyms follow as rows of their own (synonym: true, name
    # "SYNONYM  <SERVICE>"). +orderable_ien+ is the service's ORDERABLE
    # ITEMS (#101.43) entry. [] for a start that is not on file. A line off
    # this layout raises Client::RpcError; a start that is not a positive
    # integer, or a purpose not listed, sends nothing.
    def services(start_ien: 1, purpose: :ordering, synonyms: true)
      return [] unless positive_id?(start_ien) && SERVICE_PURPOSE.key?(purpose)

      mapping = DataMapper.consult_services
      client = RpmsRpc.client
      reply = mapping.in_context(client) do
        client.call_rpc(mapping.rpc_name, start_ien.to_s, SERVICE_PURPOSE.fetch(purpose), synonyms ? "1" : "0")
      end
      lines = Array(reply.is_a?(String) ? reply.split(/\r\n|\r|\n/) : reply).map(&:to_s).reject(&:empty?)
      return [] if lines.empty? || lines == [ NO_SERVICES ]

      lines.map { |line| service_row(line) }
    end
    shape :services, resource: "consults", verb: "GET", path: "/consults/services"

    PROVISIONAL_DX_PROMPT = { "O" => :optional, "R" => :required, "S" => :suppressed }.freeze
    PROVISIONAL_DX_INPUT = { "F" => :free_text, "L" => :lexicon }.freeze

    # How the consult dialog asks for a request's provisional diagnosis for
    # a service: ORQQCN PROVDX (PROVDX^ORQQCN2 -> $$PROVDX^GMRCUTL1), in OR
    # CPRS GUI CHART, the service's PROVISIONAL DX PROMPT (#123.5, 1.01) and
    # PROVISIONAL DX INPUT (1.02).
    #
    #   provisional_diagnosis_prompt(3) => { prompt: :optional, input: :lexicon }
    #
    # An unset prompt answers :required and an unset input :free_text. When the site's
    # BEHOORPA CLINICAL INDICATOR parameter is 0, every service is optional
    # free text. nil for a service not on file ("^"), and, with nothing
    # sent, for an IEN that is not a positive integer. Any other reply
    # raises Client::RpcError.
    def provisional_diagnosis_prompt(service_ien)
      return nil unless positive_id?(service_ien)

      raw = DataMapper.consult_provisional_dx.fetch_scalar(service_ien.to_s).to_s
      return nil if raw == "^"

      prompt, input = raw.split("^", -1)
      unless raw.count("^") == 1 && PROVISIONAL_DX_PROMPT.key?(prompt) && PROVISIONAL_DX_INPUT.key?(input)
        raise Client::RpcError, RpmsRpc.sanitize_error("ORQQCN PROVDX answered #{raw.inspect}, not PROMPT^INPUT")
      end

      { prompt: PROVISIONAL_DX_PROMPT.fetch(prompt), input: PROVISIONAL_DX_INPUT.fetch(input) }
    end
    shape :provisional_diagnosis_prompt, resource: "consults", verb: "GET",
                                         path: "/consults/services/{service_ien}/provisional-diagnosis-prompt"

    # What a service asks for before a request is ordered for the patient:
    # ORQQCN2 GET PREREQUISITE (PREREQ^ORQQCN2 -> PREREQ^GMRCUTL1), in OR
    # CPRS GUI CHART, the service's PREREQUISITE (#123.5, 125) with its TIU
    # objects resolved for the patient (BLRPLT^TIUSRVD), its lines joined
    # with "\n". nil when the service has none or is not on file, and, with
    # nothing sent, for a DFN or a service IEN that is not a positive
    # integer.
    def prerequisites(dfn, service_ien)
      return nil unless positive_id?(dfn) && positive_id?(service_ien)

      DataMapper.consult_prerequisites.fetch_text(service_ien.to_s, dfn.to_s)
    end
    shape :prerequisites, resource: "consults", verb: "GET", path: "/patients/{dfn}/consults/services/{service_ien}/prerequisites"

    # Whether the note editor offers the user one of the patient's
    # unresolved requests to complete: ORQQCN UNRESOLVED (UNRSLVD^ORQQCN2),
    # in OR CPRS GUI CHART.
    #
    #   unresolved(dfn) => { completable: false, show_consults: true }
    #
    # +completable+ is $$ANYPENDG^GMRCTIU: one of the patient's pending,
    # active or scheduled requests from the last GMRC CONSULT LIST DAYS
    # that the user may update. +show_consults+ is the ORWOR SHOW CONSULTS
    # parameter. A reply that is not 0 or 1 in each piece raises
    # Client::RpcError; a DFN that is not a positive integer sends nothing
    # and answers nil.
    def unresolved(dfn)
      return nil unless positive_id?(dfn)

      raw = DataMapper.consult_unresolved.fetch_scalar(dfn.to_s).to_s
      raise Client::RpcError, RpmsRpc.sanitize_error("ORQQCN UNRESOLVED answered #{raw.inspect}, not 0 or 1 ^ 0 or 1") unless raw.match?(/\A[01]\^[01]\z/)

      completable, shown = raw.split("^")
      { completable: completable == "1", show_consults: shown == "1" }
    end
    shape :unresolved, resource: "consults", verb: "GET", path: "/patients/{dfn}/consults/unresolved"

    private

    # One row of the service tree; a synonym row has no parent, children or
    # usage, and "S" in the usage piece.
    def service_row(line)
      ien, name, parent, children, usage, orderable, *rest = line.split("^", -1)
      synonym = usage == "S"
      unless rest.empty? && positive_id?(ien) && !name.to_s.empty? && (synonym || SERVICE_USAGE.key?(usage.to_s)) &&
             parent.to_s.match?(/\A\d*\z/) && [ "", "+" ].include?(children.to_s) && (orderable.nil? || orderable.match?(/\A\d*\z/))
        raise Client::RpcError, RpmsRpc.sanitize_error("ORQQCN SVC W/SYNONYMS answered #{line.inspect}, not a service row")
      end

      { ien: ien.to_i, name: name, parent_ien: id(parent), has_children: children == "+",
        usage: synonym ? nil : SERVICE_USAGE.fetch(usage.to_s), synonym: synonym, orderable_ien: id(orderable) }
    end

    def list_row(pieces)
      ien, requested, status, service, kind, findings, title, order, type = pieces
      { ien: ien.to_i, requested_at: FilemanDateParser.parse_datetime_or_date(requested.to_s),
        status: presence(status), service: presence(service), kind: presence(kind),
        significant_findings: findings == "*", title: presence(title),
        order_ien: positive_id?(order) ? order.to_i : nil, type: TYPE_BY_CODE[type.to_s] }
    end

    def record(ien, zero, result_lines)
      sender_duz, sender_name = zero[13].to_s.split(";", 2)
      { ien: ien, entered_at: FilemanDateParser.parse_datetime_or_date(zero[0].to_s),
        patient_dfn: id(zero[1]), order_ien: id(zero[2]), patient_location_ien: id(zero[3]),
        to_service_ien: id(zero[4]), from_location_ien: id(zero[5]),
        requested_at: FilemanDateParser.parse_datetime_or_date(zero[6].to_s), procedure: presence(zero[7]),
        urgency_ien: id(zero[8]), place_ien: id(zero[9]), attention_duz: id(zero[10]),
        status_ien: id(zero[11]), last_action_ien: id(zero[12]),
        sending_provider_duz: id(sender_duz), sending_provider: presence(sender_name),
        request_type: presence(zero[16]), service_rendered: presence(zero[17]),
        significant_findings: presence(zero[18]), results: result_lines.map { |line| result(line.split("^", -1)) } }
    end

    def result(pieces)
      kind = pieces[13] == "2" ? :medicine : :note
      return { kind: kind, ien: id(pieces[0]), title: presence(pieces[1]) } if kind == :note

      { kind: kind, reference: presence(pieces[0]), title: presence(pieces[1]) }
    end

    def id(value)
      positive_id?(value) ? value.to_i : nil
    end

    def fileman(value)
      case value
      when nil then ""
      when Time then FilemanDateParser.format_datetime(value)
      when Date then FilemanDateParser.format_date(value)
      else value.to_s
      end
    end

    def positive_id?(value)
      value.to_s.match?(/\A[1-9]\d*\z/)
    end

    def presence(value)
      value.to_s.empty? ? nil : value
    end
  end
end
