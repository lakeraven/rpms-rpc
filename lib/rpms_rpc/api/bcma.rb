# frozen_string_literal: true

require_relative "../client"
require_relative "../shape"
require_relative "../mappings"
require_relative "../fileman_date_parser"

module RpmsRpc
  # Bar Code Medication Administration (BCMA, PSB 3.0): what was given on the
  # unit, read from BCMA MEDICATION LOG (#53.79) against the inpatient
  # medication order it was given for. Reads only: the record of each dose
  # stays in RPMS, filed by the BCMA client (PSB TRANSACTION).
  #
  # The PSB RPCs are registered under BCMA's own client context, PSB GUI
  # CONTEXT - USER, which the demo image gives the nurse role alone; any other
  # role is refused.
  module Bcma
    extend self
    extend Shape::Declarable

    # One BCMA MEDICATION LOG entry, typed:
    #   ien             Integer, the #53.79 entry
    #   order_ien       String, the Inpatient Medications order it was given against, as BCMA, ORQQPS
    #                   and ORWPS number it: the order's IEN and its type, U (unit dose) or V (IV), "1U"
    #   medication      String, the order's drug as BCMA names it (orderable item and dose form)
    #   dosage, route   String or nil, the order's
    #   status          Symbol: :given, :held, :refused, :removed, :missing, :infusing, :stopped,
    #                   :completed, or :unknown (BCMA's U, an entry with no action status, or a code
    #                   this table does not name)
    #   status_code     String, the ACTION STATUS code as filed (G, H, R, RM, M, I, S, C, U)
    #   action_at       Time, the ACTION DATE/TIME: when the nurse took the action
    #   nurse_duz       Integer, ACTION BY: the NEW PERSON who took it
    #   nurse_initials  String or nil, that person's initials (nil when none are on file)
    #   bag_id          String or nil, an IV bag's unique id
    #   prn_reason      String or nil
    Administration = Data.define(:ien, :order_ien, :medication, :dosage, :route, :status, :status_code,
                                 :action_at, :nurse_duz, :nurse_initials, :bag_id, :prn_reason)

    # ACTION STATUS (#53.79 .09), as BAGDTL^PSBRPC2 names them; U is what the
    # cover sheet answers for an entry with none (ADM^PSBCSUTX).
    STATUSES = { "G" => :given, "H" => :held, "R" => :refused, "RM" => :removed, "M" => :missing,
                 "I" => :infusing, "S" => :stopped, "C" => :completed, "U" => :unknown }.freeze

    POSITIVE_IEN = /\A[1-9]\d*\z/
    ORDER = /\A[1-9]\d*[UV]\z/
    # The cover sheet's window, in hours either side of now: the widest the BCMA client offers (24, 48, 72).
    WINDOW_HOURS = "72"
    NO_ORDERS = "No orders To display on Coversheet"
    private_constant :POSITIVE_IEN, :ORDER, :WINDOW_HOURS, :NO_ORDERS

    # The patient's medication administrations against their inpatient orders,
    # each an Administration, in the order the cover sheet lists them (by order,
    # then most recent first). order_ien: keeps one order's ("1U"; any case).
    #
    # Underlying RPC: PSB COVERSHEET1 (RPC^PSBCSUTL, PSBCSUTL.m:17), BCMA's
    # cover sheet, sent the DFN and a 72-hour window. It lists each unit-dose
    # and IV order active within the window, and under it the order's last four
    # actions within the site's PSB MED HIST DAYS BACK (30 days unless set;
    # GETADMX^PSBCSUTY, ORD^PSBCSUTX), so this is the recent record, not the
    # whole log. Its slots for scheduled times not yet acted on carry no log
    # entry and are not administrations, so they are left out; so is a NOT
    # GIVEN entry, which the routine drops itself.
    #
    # [] when the patient has no order on the cover sheet. Raises ArgumentError
    # for a DFN that is not a positive integer or an order_ien that is not an
    # order number (nothing is sent), and Client::RpcError when the cover sheet
    # refuses (a patient with a DATE OF DEATH, DISCHRGD^PSBVDLTB), answers no
    # header, or names another patient's order, so a failed read is never an
    # empty record and another patient's doses are never returned.
    def med_administrations(dfn:, order_ien: nil)
      id = dfn.to_s
      raise ArgumentError, "dfn must be a positive integer" unless (dfn.is_a?(Integer) || dfn.is_a?(String)) && id.match?(POSITIVE_IEN)
      unless order_ien.nil? || (order_ien.is_a?(String) && order_ien.upcase.match?(ORDER))
        raise ArgumentError, "order_ien must be an inpatient order number such as \"1U\" or \"2V\""
      end

      mapping = DataMapper.bcma_coversheet
      client = RpmsRpc.client
      lines = mapping.in_context(client) { client.call_rpc_lines(mapping.rpc_name, id, WINDOW_HOURS) }
      administrations = parse(Array(lines).map(&:to_s), id)
      order_ien ? administrations.select { |a| a.order_ien == order_ien.upcase } : administrations
    end
    shape :med_administrations, resource: "bcmas", verb: "GET", path: "/patients/{dfn}/bcmas/med-administrations"

    private

    # RESULTS(0) is the line count; line 1 is UD^PB^IV^flag^text (flag 1, data
    # follows; -1, none, with the reason); then a block per order: ORD, its
    # ORC/ORF/DD/ADD/SOL/ID lines, its ADM lines (each with CMT lines), END.
    def parse(lines, dfn)
      lines = lines.drop(1) if lines.first.to_s.match?(/\A\d+\z/)
      _, _, _, flag, text = lines.first.to_s.split("^", 5)
      if flag == "-1"
        return [] if text.to_s.strip == NO_ORDERS

        raise Client::RpcError, RpmsRpc.sanitize_error("PSB COVERSHEET1 refused: #{text}")
      end
      raise Client::RpcError, "PSB COVERSHEET1 answered no cover sheet header" unless flag == "1"

      order = nil
      lines.drop(1).each_with_object([]) do |line, administrations|
        pieces = line.split("^", -1)
        case pieces[0]
        when "ORD"
          raise Client::RpcError, "PSB COVERSHEET1 answered an order of another patient; nothing is returned" unless pieces[1] == dfn

          order = pieces
        when "END" then order = nil
        when "ADM"
          raise Client::RpcError, "PSB COVERSHEET1 answered an administration outside an order" unless order
          next if pieces[3].to_s.empty? # a scheduled time with no log entry: not an administration

          administrations << administration(order, pieces)
        end
      end
    end

    # ORD ^3 order number, ^9 drug, ^10 dosage, ^11 route; ADM ^3 bag, ^4 log
    # entry, ^5 action status, ^6 action date/time, ^7 initials ("***" for
    # none), ^8 ACTION BY, ^9 PRN reason (PSBCSUTL.m #8994 description, ADM^PSBCSUTX).
    def administration(order, adm)
      Administration.new(
        ien: Integer(adm[3]), order_ien: order[2], medication: order[8].to_s.strip,
        dosage: blank_nil(order[9]), route: blank_nil(order[10]),
        status: STATUSES.fetch(adm[4], :unknown), status_code: adm[4].to_s,
        action_at: FilemanDateParser.parse_datetime(adm[5]), nurse_duz: adm[7].to_i,
        nurse_initials: adm[6] == "***" ? nil : blank_nil(adm[6]),
        bag_id: blank_nil(adm[2]), prn_reason: blank_nil(adm[8])
      )
    end

    def blank_nil(value)
      text = value.to_s.strip
      text.empty? ? nil : text
    end
  end
end
