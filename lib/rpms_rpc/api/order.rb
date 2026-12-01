# frozen_string_literal: true

require_relative "../shape"
require_relative "../mappings"
require_relative "../valid_signature"
require_relative "../fileman_date_parser"

module RpmsRpc
  # Symbolic API for clinical orders — list-side, a patient's orders and
  # the patient's unsigned actions, plus per-order result reads,
  # order-sheet catalog reads for the order-review surface, order checks
  # when an order is accepted, filing a new unsigned order, and signing
  # and releasing orders.
  # Underlying RPCs (layouts per FOIA ORWOR.m / ORWORR.m / ORWDXC.m, #220,
  # #454, #455, and stock ORWDX.m / ORWU.m, #456):
  # ORWOR UNSIGN, ORWORR AGET, ORWOR RESULT,
  # ORWOR RESULT HISTORY, ORWOR ACTION TEXT, ORWOR EXPIRED, ORWOR SHEETS,
  # ORWOR TSALL, ORWDXC ACCEPT, ORWDX SAVE, ORWU VALIDSIG, ORWDX SEND,
  # ORWPFSS IS PFSS ACTIVE?, ORWDXA ISACTOI, OREVNTX1 DLGIEN, ORIMO ISIVQO,
  # ORDEA CSVALUE.
  module Order
    extend self
    extend Shape::Declarable

    # Order view ids from ORDSTS^ORCHANG2 (ORCHANG2.m:37-63), which AGET
    # takes as FILTER (ORWORR.m:25,34) -- the list REVSTS^ORWORDG serves.
    FILTER_IDS = {
      all:                              "1",
      active:                           "2",
      current:                          "23",
      discontinued:                     "3",
      discontinued_or_entered_in_error: "28",
      completed_or_expired:             "4",
      expiring:                         "5",
      pending:                          "7",
      on_hold:                          "18",
      new:                              "19",
      unsigned:                         "11",
      unverified:                       "8",
      unverified_by_nursing:            "9",
      unverified_by_clerk:              "10",
      unverified_chart_review:          "20",
      verbal:                           "13",
      verbal_unsigned:                  "14",
      flagged:                          "12",
      recent_activity:                  "6",
      delayed:                          "24",
      delayed_admission:                "15",
      delayed_transfer:                 "17",
      delayed_discharge:                "16",
      delayed_return_from_or:           "25",
      delayed_manual_release:           "26",
      lapsed:                           "22"
    }.freeze

    # AGET's own default display group (ORWORR.m:33).
    DEFAULT_DISPLAY_GROUP = 1

    # CDL on a CHK2LST row (ORKCHK.m:114-115). 99, blank, or anything else
    # is unknown (ORCHECK.m:88) and requires an override, as does high.
    CDL_SEVERITY = {
      "1" => :high,
      "2" => :moderate,
      "3" => :low
    }.freeze

    # ORKCHK.m:20-21 writes ^^^Order Checking Unavailable - ... (the text
    # is the reason). CHK2LST drops a row whose raw CDL piece is blank
    # (FOIA ORWDXC.m:145, stock WorldVistA ORWDXC.m:151), so that row
    # normally never reaches the wire. The fail-closed branch in
    # parse_chk2lst_row is defensive for a row that does. The reported
    # reason is "order checks unavailable: " plus that server text.
    ORDER_CHECKING_UNAVAILABLE = "Order Checking Unavailable"

    # FDBDOWN^ORCHECK (WorldVistA ORCHECK.m:192-199) writes this sentence
    # when drug checks did not run. Matched at any check ien or CDL.
    INCOMPLETE_CHECK_TEXT = "These checks could not be completed for this patient:"

    # CHKRMT^ORKCHK (WorldVistA ORKCHK.m:133-144) emits this on ACCEPT for
    # PS/RA when remote data is missing. RETURN^ORCHECK keeps pieces 2-4,
    # and CHK2LST parks check ien 99 in the RDI slot (WorldVistA
    # ORWDXC.m:149,152).
    REMOTE_ORDER_CHECKING_UNAVAILABLE = "Remote Order Checking not available"

    # ||<key>&<line> (WorldVistA ORCHECK.m:199). Key is up to the first &.
    EXTENDED_TEXT = /\A\|\|([^&]*)&(.*)\z/

    # DFN, location, and the orderable-item pointer. No sign, suffix, or
    # leading zero. invalid_id? is looser and stays shared by other methods.
    CANONICAL_ID = /\A[1-9]\d*\z/

    # IFN;ACT, piece 1 of ORWREC (ORWDX.m:170). Both halves are positive
    # canonical integers: no sign, no whitespace, no leading zero.
    ORDER_ACTION_ID = /\A[1-9]\d*;[1-9]\d*\z/

    # An ORDER (#100) id as the order reads take it: IFN, or IFN;ACT for one action.
    ORDER_ID = /\A[1-9]\d*(;[1-9]\d*)?\z/

    # ORWSIG^ORWREL^ORWNATR after the order id. SEND splits those pieces
    # at ORWDX.m:176 (format comment ORWDX.m:170). CHKACT^ORWDXR
    # (ORWDXR.m:152-163) sets action ES when ORWSIG=1 and DUZ holds the
    # ORES key (ORWDXR.m:156). ORWREL sets RS (ORWDXR.m:159), or OC when
    # the nature is W (ORWDXR.m:158).
    SIGN_RELEASE_ORWREC = "1^1^E"
    # VALIDSIG's exact reply "0". Not the success token "1", so this
    # client does not call ORWDX SEND. The SEND tag (ORWDX.m:168) does
    # not check VALIDSIG.
    SIGN_RELEASE_REFUSED = "electronic signature was not accepted"
    # VALIDSIG replied nil, empty, or any text other than exactly "1"
    # or "0". The signature was not confirmed, so SEND is not called.
    SIGN_RELEASE_UNCONFIRMED = "electronic signature could not be confirmed"
    # Piece 2 exactly "S": signed as requested; this call did not release it.
    # The "S" is the request's own ORWSIG echoed back (ORWDX.m:192), so it is
    # not proof that a signature was affixed (a no-signature order returns it too).
    # (ORWDX.m:189-193). Exactly "RS" is released: "R" when released and
    # "S" when ORWSIG'=2.
    SIGN_RELEASE_SIGNED = "signed as requested, which the reply echoes and does not prove; this call did not release it"
    # SEND ran. The reply does not prove this order's outcome.
    SIGN_RELEASE_UNKNOWN = "unknown outcome; check the order before retrying"
    # provider_duz is not the DUZ the client is signed on as, or the client
    # cannot name its signed-on user. SEND signs as the session user, so
    # SEND is not called.
    SIGN_RELEASE_NOT_SESSION_USER = "provider duz is not the signed-on session user"
    # ^E^ keeps the text after ORWERR's code. A code with no text does
    # not use the code as the text. EN^ORCSEND signs before the release
    # action can fail (FOIA ORCSEND.m:11-13, :72-73), so the order may
    # already be signed. The reason also says to check the order before
    # retrying.
    SIGN_RELEASE_MAYBE_SIGNED = "the order may already be signed; check the order before retrying"

    # Filler namespace spliced into a |-delimited ORX record
    # (WorldVistA ORWDXC.m:38,47).
    CANONICAL_FILLER_ID = /\A[A-Z][A-Z0-9]*\z/

    # OIL package piece (USID^ORWDXC, WorldVistA ORWDXC.m:110-125).
    CANONICAL_PACKAGE = /\A[A-Z][A-Z0-9]*\z/

    # FOIA ORWDXC.m:39 builds "A" (additive) or "B;<volume>". "B" alone is
    # the TYPE piece USID reads before the semicolon. Volume is free dialog
    # text; stock passes it unchanged to ENDDIV^PSJORUTL (WorldVistA
    # ORWDXC.m:117-119). A volume is non-empty and contains neither "|"
    # nor "^".
    PSIV_PKGINFO = /\A(?:A|B|B;[^|^]+)\z/

    # OPOS^ORWDXC (WorldVistA ORWDXC.m:53,214-229) shows the incomplete
    # banner once per broker job and then deletes it, so a later ACCEPT
    # for that patient can look complete. This memo copies that for one
    # client object: a DFN sticks when a raw reply line carries the
    # incomplete-checks banner or the remote-checking row (check ien 99,
    # or that sentence), even if the reply fails closed. An empty reply
    # does not. RpcError and ParseError from ORWDXC ACCEPT stick the DFN
    # too; a timeout or connection error does not. The memo is keyed in
    # an ObjectSpace::WeakKeyMap, which compares keys with eql? and hash,
    # not strict object identity, and holds the key weakly so a discarded
    # client can be collected. The value is a Hash of DFN strings and must
    # not reference the client.
    # A different DFN starts clean, as does a client that is not eql? to
    # the one that recorded the banner.
    #
    # The incomplete-checks memory follows the client object, so a host
    # must reuse one client object per broker connection. A fresh wrapper
    # per request around a shared connection loses it, and OPOS then hides
    # the banner (ORWDXC.m:53,214-229).
    #
    # check holds RpmsRpc.synchronize_wire across the ACCEPT call_rpc and
    # the memo update. That is the client's reentrant Monitor when the
    # client defines #synchronize_wire, otherwise MODULE_WIRE_LOCK — the
    # same lock call_rpc takes, so there is one lock order with the
    # client's wire lock. Nested use reenters, including from inside a
    # host's synchronize_wire sequence, instead of deadlocking on a
    # second mutex. Two checks on that client run in the order the
    # broker ran them. SESSION_INCOMPLETE guards the WeakKeyMap only and
    # is never held while calling the RPC.
    #
    # A reconnect on the same client object over-reports. The new broker
    # job has an empty OPOS global, and this memo still says the DFN was
    # incomplete. That errs safe: the result stays incomplete and still
    # requires an override.
    SESSION_INCOMPLETE = Mutex.new
    SESSION_INCOMPLETE_DFNS = ObjectSpace::WeakKeyMap.new
    SESSION_INCOMPLETE_REASON =
      "order checks were reported incomplete earlier in this broker session"
    private_constant :SESSION_INCOMPLETE, :SESSION_INCOMPLETE_DFNS, :SESSION_INCOMPLETE_REASON

    # One CHK2LST row: ORID^checkIEN^CDL^text (FOIA ORWDXC.m:138-147,
    # stock WorldVistA ORWDXC.m:128-154). check_ien is the ORDER CHECKS
    # (#100.8) pointer, the check type. ||<key>&<line> stores <line> as
    # text and <key> as extended_text_key; plain text has a nil key.
    # Incomplete when the text is the FDBDOWN banner, the check ien is
    # "99", or the text starts with the CHKRMT remote-checking sentence.
    Check = Data.define(:order_id, :check_ien, :severity, :text, :extended_text_key) do
      def incomplete?
        check_ien == "99" ||
          text.start_with?(REMOTE_ORDER_CHECKING_UNAVAILABLE) ||
          text.include?(INCOMPLETE_CHECK_TEXT)
      end

      def override_required?
        severity == :high || severity == :unknown || incomplete?
      end
    end

    # Whole ACCEPT reply. Unavailable results have no checks; an empty or
    # unreadable reply cannot be told from a failure, so it fails closed.
    # complete? is false when the reply is unavailable, any check is
    # incomplete, or this client already saw an incomplete check for the
    # same DFN (the OPOS memo above). incomplete_reason names those checks,
    # or names that order checks were reported incomplete earlier in this
    # broker session. It is nil when the result is complete, and nil when
    # the reply is unavailable (that case uses unavailable_reason).
    # override_required? is true whenever the result is not complete, and
    # also for a high or unknown check.
    CheckResult = Data.define(:available, :unavailable_reason, :checks, :incomplete_reason) do
      def self.ready(checks, incomplete_reason: nil)
        new(available: true, unavailable_reason: nil, checks: checks.freeze,
            incomplete_reason: incomplete_reason&.freeze)
      end

      def self.unavailable(reason)
        new(available: false, unavailable_reason: reason.to_s.freeze, checks: [].freeze,
            incomplete_reason: nil)
      end

      def available? = available

      def complete?
        available && incomplete_reason.nil? && checks.none?(&:incomplete?)
      end

      def override_required?
        !complete? || checks.any?(&:override_required?)
      end
    end

    # CSTS on the GETFLDS header (ORWORR.m:146,150). A save may leave only
    # unreleased (11) or delayed (10); EN^ORCSAVE does not release
    # (ORWDX.m:128-130). 5 and 6 are the pending and active codes the
    # header's status piece carries when the order has already moved on.
    SAVE_STATUS_UNRELEASED = 11
    SAVE_STATUS_DELAYED = 10
    SAVE_STATUS_NAMES = {
      5 => "PENDING",
      6 => "ACTIVE",
      SAVE_STATUS_DELAYED => "DELAYED",
      SAVE_STATUS_UNRELEASED => "UNRELEASED"
    }.freeze
    # "~IFN;ACT" is piece 1 of GETFLDS (ORWORR.m:150). IFN and ACT are
    # positive canonical integers: no sign, no whitespace, no leading zero.
    SAVE_HEADER_ID = /\A~([1-9]\d*);([1-9]\d*)\z/
    # CSTS, piece 6 (ORWORR.m:146,150). Canonical, so a leading zero is
    # not the integer it looks like ("011" is not status 11).
    SAVE_STATUS = /\A(?:0|[1-9]\d*)\z/
    # "^" is an M piece separator. $C(0) through $C(31) and $C(127) are
    # the controls a dialog name or a response must not carry; $C(30) and
    # $C(31) sit in that range.
    WIRE_CONTROL = /[\x00-\x1f\x7f]/

    # The patient's unsigned order actions the signed-on user may sign.
    # Each row: { order_id: "IFN;ACT", ien:, action_ien: }.
    #
    # UNSIGN(LST,ORVP,HAVE) (ORWOR.m:114) takes the PATIENT; the user is the
    # session DUZ. It answers nothing when that user lacks ORES (ORWOR.m:116)
    # or OR UNSIGNED ORDERS ON EXIT is off (ORWOR.m:120), which reads the
    # same as "none unsigned".
    def unsigned_for_patient(dfn)
      return [] if invalid_id?(dfn)

      Array(DataMapper.orders_unsigned.fetch_many(dfn.to_s)).map do |row|
        ien, action = row[:order_id].to_s.split(";", 2)
        { order_id: row[:order_id], ien: ien.to_i, action_ien: action.to_i }
      end
    end
    shape :unsigned_for_patient, resource: "orders", verb: "GET", path: "/patients/{dfn}/orders/unsigned"

    # A patient's orders under one ORCHANG2 view (FILTER_IDS) and display
    # group (a file 100.98 IEN). Each row:
    # { order_id: "IFN;ACT", ien:, display_group_ien:, action_datetime:,
    #   event_ien:, event_name: } (ORWORR1.m:11). No order text: AGET does
    # not return it.
    def list(dfn, filter: :active, display_group: DEFAULT_DISPLAY_GROUP)
      return [] if invalid_id?(dfn)

      filter_id = FILTER_IDS[filter]
      raise ArgumentError, "unknown filter: #{filter.inspect}" if filter_id.nil?

      reply = RpmsRpc.client.call_rpc(DataMapper.orders_list.rpc_name,
                                      dfn.to_s, filter_id, display_group.to_s)
      DataMapper.orders_list.parse_many(drop_aget_header(reply))
    end
    shape :list, resource: "orders", verb: "GET", path: "/patients/{dfn}/orders"

    # The DISPLAY GROUP (#100.98) IEN for a display group name, the value
    # #list takes as display_group: ORWORDG IEN (IEN^ORWORDG, the B index;
    # the name as filed, e.g. "ALL SERVICES", "LABORATORY"). nil when no
    # group has that name.
    def display_group_ien(name)
      return nil if name.to_s.strip.empty? || name.to_s.include?("^")

      raw = DataMapper.order_display_group_ien.fetch_scalar(name.to_s)
      raw.to_s.match?(/\A[1-9]\d*\z/) ? raw.to_i : nil
    end
    shape :display_group_ien, resource: "orders", verb: "GET", path: "/orders/display-group-ien"

    # Whether order checking is on at this site: ORWDXC ON (ON^ORWDXC),
    # the ORK SYSTEM ENABLE/DISABLE parameter at the division, system or
    # package. true for "E", false for "D"; any other reply raises
    # Client::RpcError rather than reading as either.
    def checking_enabled?
      raw = DataMapper.order_checking_state.fetch_scalar.to_s
      return true if raw == "E"
      return false if raw == "D"

      raise Client::RpcError, "ORWDXC ON answered #{raw.inspect}, neither E nor D"
    end
    shape :checking_enabled?, resource: "orders", verb: "GET", path: "/orders/checking-enabled"

    # Whether PFSS (Patient Financial Services System) is active, so an
    # order carries its visit string: ORWPFSS IS PFSS ACTIVE? (PFSSACTV^ORWPFSS),
    # in OR CPRS GUI CHART. true for 1, false for 0; any other reply raises
    # Client::RpcError. The IHS routine answers 0 once IB patch 286 is in.
    def pfss_active?
      raw = DataMapper.orwpfss_active.fetch_scalar.to_s
      raise Client::RpcError, RpmsRpc.sanitize_error("ORWPFSS IS PFSS ACTIVE? answered #{raw.inspect}, neither 0 nor 1") unless %w[0 1].include?(raw)

      raw == "1"
    end
    shape :pfss_active?, resource: "orders", verb: "GET", path: "/orders/pfss-active"

    # Why an orderable item (#101.43) may no longer be ordered: ORWDXA
    # ISACTOI (ISACTOI^ORWDXA), in OR CPRS GUI CHART, the routine's
    # "<name> has been inactivated and may not be ordered anymore." for an
    # item past its INACTIVATED date. nil for an item that may be ordered.
    def orderable_inactive_message(orderable_ien)
      return nil unless orderable_ien.to_s.match?(/\A[1-9]\d*\z/)

      message = DataMapper.order_orderable_item_inactive.fetch_scalar(orderable_ien.to_s).to_s.strip
      message.empty? ? nil : message
    end
    shape :orderable_inactive_message, resource: "orders", verb: "GET", path: "/orders/orderables/{orderable_ien}/inactive-message"

    # The ORDER DIALOG (#101.41) IEN for a dialog's name ("PSJ OR PAT OE"):
    # OREVNTX1 DLGIEN (DLGIEN^OREVNTX1), in OR CPRS GUI CHART. nil when no
    # dialog has that name.
    def dialog_ien(name)
      return nil if name.to_s.strip.empty? || name.to_s.include?("^")

      raw = DataMapper.order_dialog_ien.fetch_scalar(name.to_s).to_s
      return nil if raw.empty?
      raise Client::RpcError, RpmsRpc.sanitize_error("OREVNTX1 DLGIEN answered #{raw.inspect}, not an IEN") unless raw.match?(/\A[1-9]\d*\z/)

      raw.to_i
    end
    shape :dialog_ien, resource: "orders", verb: "GET", path: "/orders/dialog-ien"

    # Whether an order dialog is an IV quick order, a TYPE Q dialog of the IV
    # RX display group: ORIMO ISIVQO (ISIVQO^ORIMO), in OR CPRS GUI CHART.
    # false for a dialog not on file.
    def iv_quick_order?(dialog_ien)
      return false unless dialog_ien.to_s.match?(/\A[1-9]\d*\z/)

      raw = DataMapper.order_dialog_iv_quick_order.fetch_scalar(dialog_ien.to_s).to_s
      raise Client::RpcError, RpmsRpc.sanitize_error("ORIMO ISIVQO answered #{raw.inspect}, neither 0 nor 1") unless %w[0 1].include?(raw)

      raw == "1"
    end
    shape :iv_quick_order?, resource: "orders", verb: "GET", path: "/orders/dialogs/{dialog_ien}/iv-quick"

    # Whether one of the patient's medication orders is for a controlled
    # substance, as the signing dialog asks before it takes a signature:
    # ORDEA CSVALUE (CSVALUE^ORDEA), in OR CPRS GUI CHART, the order's
    # orderable item checked for its pharmacy package (unit dose, IV and
    # inpatient orders as inpatient; outpatient as outpatient). An order that
    # is no medication order is no controlled substance.
    #
    # ORDEA CSVALUE takes the order alone, so this takes the patient too and
    # asks only about an order on the patient's list (patients_orders, ORWORR
    # AGET under the :all filter; rpms-rpc#919): nil for an order that is not
    # the patient's, with only that read sent; nil, with nothing sent, for a
    # DFN or an order IEN that is not a positive integer.
    def controlled_substance?(dfn, order_ien)
      return nil if invalid_id?(dfn) || invalid_id?(order_ien)
      return nil unless patients_order?(dfn, order_ien)

      raw = DataMapper.order_controlled_substance.fetch_scalar(order_ien.to_s).to_s
      raise Client::RpcError, RpmsRpc.sanitize_error("ORDEA CSVALUE answered #{raw.inspect}, neither 0 nor 1") unless %w[0 1].include?(raw)

      raw == "1"
    end
    shape :controlled_substance?, resource: "orders", verb: "GET", path: "/patients/{dfn}/orders/{order_ien}/controlled-substance"

    # The patient's delayed-order events still waiting (admission,
    # transfer, discharge): [{ event_ien:, text: }]. OREVNTX PAT
    # (PAT^OREVNTX): each PATIENT EVENT (#100.2) entry on the AE index that
    # has not lapsed, been processed, or got child events, as
    # PATEVT^"Delayed <event>", under a count line. [] when there is none.
    def delayed_events(dfn)
      return [] unless strict_positive_id?(dfn)

      lines = DataMapper.order_delayed_events.lines!(dfn.to_s)
      lines = lines.drop(1) if lines.first.to_s.match?(/\A\d+\z/)
      lines.map do |line|
        ien, text = line.split("^", 2)
        raise Client::RpcError, "OREVNTX PAT answered #{line.inspect}" unless strict_positive_id?(ien)

        { event_ien: ien.to_i, text: text.to_s }
      end
    end
    shape :delayed_events, resource: "orders", verb: "GET", path: "/patients/{dfn}/orders/delayed-events"

    # The text the signature dialog requires a provider to read before
    # signing a controlled substance order: ORDEA DEATEXT (DEATEXT^ORDEA), in
    # OR CPRS GUI CHART, the system's OR DEA TEXT parameter, one string per
    # line. [] when the site sets none.
    def dea_text
      DataMapper.order_dea_text.lines!.map(&:to_s)
    end
    shape :dea_text, resource: "orders", verb: "GET", path: "/orders/dea-text"

    # What the signature dialog shows for a controlled substance order:
    # ORDEA SIGINFO (SIGINFO^ORDEA), in OR CPRS GUI CHART.
    #
    #   dea_signing_info(dfn, provider_duz = nil)
    #   => { patient:, issued_on:, provider:, address: [lines], dea:, dea_x: }
    #
    # +patient+ is the patient's name, +issued_on+ the server's today as a
    # Date, +provider+ the provider's name (the signed-on user by default),
    # +address+ the user's INSTITUTION (#4) address lines (or the routine's
    # "No Address on record" lines), +dea+ the provider's DEA number and
    # +dea_x+ the detox number, nil when there is none. nil, with nothing
    # sent, for a DFN or provider that is not a positive integer. A reply off
    # this layout raises Client::RpcError.
    def dea_signing_info(dfn, provider_duz = nil)
      provider_duz ||= RpmsRpc.client.duz
      return nil unless strict_positive_id?(dfn.to_s) && strict_positive_id?(provider_duz.to_s)

      lines = DataMapper.order_dea_signing_info.lines!(dfn.to_s, provider_duz.to_s).map(&:to_s)
      issued = lines[1].to_s[/\ADate of Issuance: (.+)\z/, 1]
      provider = lines[2].to_s[/\AProvider: (.*)\z/, 1]
      dea, dea_x = lines.last.to_s.match(/\ADEA: (.*?)(?:  DEA X: (.*))?\z/)&.captures
      unless lines.size >= 4 && issued && provider && lines.last.to_s.start_with?("DEA: ")
        raise Client::RpcError, RpmsRpc.sanitize_error("ORDEA SIGINFO answered #{lines.size} lines off the signature dialog's layout")
      end

      { patient: lines[0], issued_on: (Date.strptime(issued, "%b %d, %Y") rescue nil), provider: provider,
        address: lines[3...-1], dea: dea.to_s.empty? ? nil : dea, dea_x: dea_x.to_s.empty? ? nil : dea_x }
    end
    shape :dea_signing_info, resource: "orders", verb: "GET", path: "/patients/{dfn}/orders/dea-signing-info"

    # One of the patient's orders, as the Orders tab reads one: ORWORR
    # GETBYIFN (GETBYIFN^ORWORR), in OR CPRS GUI CHART. +order_id+ is an
    # ORDER (#100) IEN, the order's current action, or "IFN;ACT" for one
    # action. The fields are summaries' (the header and its text lines).
    #
    # ORWORR GETBYIFN takes the order alone, so find takes the patient too
    # and reads only an order on the patient's list (patients_orders, ORWORR
    # AGET under the :all filter; rpms-rpc#919): nil for an order that is not
    # the patient's, with only that read sent; nil, with nothing sent, for a
    # DFN or an id that is not a positive integer or IFN;ACT. A line off the
    # layout raises Client::RpcError.
    def find(dfn, order_ien)
      return nil unless strict_positive_id?(dfn.to_s) && order_ien.to_s.match?(/\A[1-9]\d*(;[1-9]\d*)?\z/)
      return nil unless patients_order?(dfn, order_ien.to_s.split(";").first)

      order = DataMapper.order_by_ifn.lines!(order_ien.to_s).each_with_object([]) do |line, orders|
        if line.start_with?("~") then orders << details_header(line.delete_prefix("~").split("^", -1))
        elsif line.start_with?("t") && orders.last then orders.last[:text] << line.delete_prefix("t")
        else raise Client::RpcError, "ORWORR GETBYIFN answered #{line.inspect}"
        end
      end.first
      order&.tap { |o| o[:text].pop while o[:text].last&.strip&.empty? }
    end
    shape :find, resource: "orders", verb: "GET", path: "/patients/{dfn}/orders/{order_ien}"

    # The PATIENT EVENT (#100.2) one of the patient's orders is delayed
    # until: OREVNTX1 ODPTEVID (ODPTEVID^OREVNTX1), in OR CPRS GUI CHART, as
    # an IEN; nil when the order waits on none.
    #
    # It takes the order alone, so this reads only an order on the patient's
    # list (patients_orders; rpms-rpc#919): nil for an order that is not the
    # patient's, with only that read sent; nil, with nothing sent, for a DFN
    # or an order IEN that is not a positive integer.
    def patient_event_ien(dfn, order_ien)
      return nil unless strict_positive_id?(dfn.to_s) && strict_positive_id?(order_ien.to_s)
      return nil unless patients_order?(dfn, order_ien)

      raw = DataMapper.order_patient_event.fetch_scalar(order_ien.to_s).to_s
      return nil if raw.empty?
      raise Client::RpcError, RpmsRpc.sanitize_error("OREVNTX1 ODPTEVID answered #{raw.inspect}, not an IEN") unless strict_positive_id?(raw)

      raw.to_i
    end
    shape :patient_event_ien, resource: "orders", verb: "GET", path: "/patients/{dfn}/orders/{order_ien}/event-ien"

    EVENT_TYPES = { "A" => :admission, "D" => :discharge, "T" => :transfer, "O" => :operating_room, "M" => :manual_release }.freeze

    # One of the patient's delayed-order events, as the release dialog reads
    # it: OREVNTX1 GTEVT (GTEVT^OREVNTX1), in OR CPRS GUI CHART, the OE/RR
    # RELEASE EVENT (#100.5) the PATIENT EVENT (#100.2) stands for.
    #
    #   event(dfn, event_ien) => { type:, event_ien:, name:, display_name:, dialog_ien: }
    #
    # +type+ is :admission, :discharge, :transfer, :operating_room or
    # :manual_release (the parent event's type when it has one). It takes
    # the patient event alone, so this reads only an event on the patient's
    # delayed-event list (delayed_events, OREVNTX PAT): nil for an event the
    # list does not give, with only that read sent; nil, with nothing sent,
    # for a DFN or an IEN that is not a positive integer. A reply off the
    # layout raises Client::RpcError.
    def event(dfn, event_ien)
      return nil unless strict_positive_id?(dfn.to_s) && strict_positive_id?(event_ien.to_s)
      return nil unless delayed_events(dfn).any? { |e| e[:event_ien] == event_ien.to_i }

      raw = DataMapper.order_event.fetch_scalar(event_ien.to_s).to_s
      return nil if raw.empty?

      type, ien, name, display, dialog = raw.split("^", -1)
      unless EVENT_TYPES.key?(type) && strict_positive_id?(ien.to_s) && !name.to_s.empty?
        raise Client::RpcError, RpmsRpc.sanitize_error("OREVNTX1 GTEVT answered #{raw.inspect}, not TYPE^EVENT^NAME^DISPLAY^DIALOG")
      end

      { type: EVENT_TYPES.fetch(type), event_ien: ien.to_i, name: name, display_name: display.to_s.empty? ? nil : display,
        dialog_ien: strict_positive_id?(dialog.to_s) ? dialog.to_i : nil }
    end
    shape :event, resource: "orders", verb: "GET", path: "/patients/{dfn}/orders/events/{event_ien}"

    # The actions VALID^ORCACT0 judges, by the code CPRS sends for each.
    ACTIONS = {
      discontinue: "DC", hold: "HD", release_hold: "RL", renew: "RN", copy: "RW", change: "XX", transfer: "XFR",
      flag: "FL", unflag: "UF", sign: "ES", verify: "VR", chart_review: "CR", complete: "CP", alert: "AL",
      release: "MN", change_event: "EV", refill: "RF"
    }.freeze

    # Whether an action may be taken on one of the patient's orders, as the
    # Orders tab asks before it offers the action: ORWDXA VALID (VALID^ORWDXA
    # -> $$VALID^ORCACT0), in OR CPRS GUI CHART.
    #
    #   action_validity(dfn, order_ien, :release_hold)
    #   => { valid: false, reason: "Orders not on hold cannot be released!" }
    #
    # +action+ is a key of ACTIONS (a Symbol or its String); +order_ien+ an ORDER (#100) IEN, or
    # "IFN;ACT" for one action. { valid: true, reason: nil } when the routine
    # answers nothing, else false with its reason. +provider_duz+, the
    # signed-on user by default, is read only to renew an IV order.
    #
    # ORWDXA VALID takes the order alone, so this takes the patient too and
    # asks only about an order on the patient's list (patients_orders, ORWORR
    # AGET under the :all filter; rpms-rpc#919): nil for an order that is not
    # the patient's, with only that read sent; nil, with nothing sent, for an
    # action that is not a key of ACTIONS, or a DFN, id or provider that is
    # not one.
    def action_validity(dfn, order_ien, action, provider_duz = nil)
      code = ACTIONS[action.to_s.to_sym]
      provider_duz ||= RpmsRpc.client.duz
      return nil unless code && strict_positive_id?(dfn.to_s) && strict_positive_id?(provider_duz.to_s)
      return nil unless order_ien.to_s.match?(/\A[1-9]\d*(;[1-9]\d*)?\z/) && patients_order?(dfn, order_ien.to_s.split(";").first)

      reason = DataMapper.order_action_valid.fetch_scalar(order_ien.to_s, code, provider_duz.to_s).to_s.strip
      { valid: reason.empty?, reason: reason.empty? ? nil : reason }
    end
    shape :action_validity, resource: "orders", verb: "GET", path: "/patients/{dfn}/orders/{order_ien}/action-validity"

    # Whether one of the patient's orders requires a signature, as the
    # signing dialog asks of each order: ORWD1 SIG4ONE (SIG4ONE^ORWD1), in OR
    # CPRS GUI CHART. true for 1, false for 0; any other reply raises
    # Client::RpcError.
    #
    # It takes the order alone, so this asks only about an order on the
    # patient's list (patients_orders; rpms-rpc#919): nil for an order that
    # is not the patient's, with only that read sent; nil, with nothing sent,
    # for a DFN or an id that is not a positive integer or IFN;ACT.
    def signature_required?(dfn, order_ien)
      return nil unless strict_positive_id?(dfn.to_s) && order_ien.to_s.match?(/\A[1-9]\d*(;[1-9]\d*)?\z/)
      return nil unless patients_order?(dfn, order_ien.to_s.split(";").first)

      raw = DataMapper.order_signature_required.fetch_scalar(order_ien.to_s).to_s
      raise Client::RpcError, RpmsRpc.sanitize_error("ORWD1 SIG4ONE answered #{raw.inspect}, neither 0 nor 1") unless %w[0 1].include?(raw)

      raw == "1"
    end
    shape :signature_required?, resource: "orders", verb: "GET", path: "/patients/{dfn}/orders/{order_ien}/signature-required"

    # The ORDER REASON (#100.03) the discontinue dialog files when the
    # requesting provider cancels an order, Requesting Physician Cancelled
    # (synonym REQ): ORWDXA DCREQIEN (DCREQIEN^ORWDXA), in OR CPRS GUI
    # CHART, as an IEN; nil when the site has no such reason.
    def requesting_physician_cancelled_reason_ien
      raw = DataMapper.order_requesting_physician_cancelled_reason.fetch_scalar.to_s
      return nil if raw.empty?
      raise Client::RpcError, RpmsRpc.sanitize_error("ORWDXA DCREQIEN answered #{raw.inspect}, not an IEN") unless strict_positive_id?(raw)

      raw.to_i
    end
    shape :requesting_physician_cancelled_reason_ien, resource: "orders", verb: "GET", path: "/orders/requesting-physician-cancelled-reason-ien"

    # How DEVINFO^ORWD2 says each copy is asked for, by the flag it answers.
    PRINT_PROMPTS = { "*" => :none, "0" => :auto, "1" => :prompt_with_device, "2" => :prompt_only }.freeze
    PRINT_COPIES = %i[chart label requisition work_copy].freeze
    # The ORDERS flag DEVINFO reads for an order the dialog signed or released.
    PRINT_FLAGS = { released: "R", signed: "S" }.freeze

    # What the signing dialog prints for the orders it signed or released,
    # and how it asks: ORWD2 DEVINFO (DEVINFO^ORWD2), in OR CPRS GUI CHART.
    #
    #   copies_to_print(dfn, location_ien, { "4;1" => :released })
    #   => { copies: { chart: { prompt: :none, device: nil }, label: {...}, requisition: {...}, work_copy: {...} },
    #        orders: [{ order_id: "4;1", chart: false, label: false, requisition: false, service: true, work_copy: false }] }
    #
    # +orders+ maps each ORDER (#100) id, IFN or IFN;ACT, to :released or
    # :signed; +location_ien+ is the HOSPITAL LOCATION (#44) whose ORPF
    # parameters apply; +nature+ is the NATURE OF ORDER (#100.02) code,
    # E (ELECTRONICALLY ENTERED) by default. A copy's prompt is :none,
    # :auto, :prompt_with_device or :prompt_only, nil when the location's
    # ORPF PROMPT parameter is unset; its device is the default DEVICE as
    # "IEN;NAME", nil when none. Each order says which copies print for it;
    # the routine adds any blood bank child orders.
    #
    # DEVINFO takes the orders alone, so this asks only about orders on the
    # patient's list (patients_orders, ORWORR AGET under the :all filter;
    # rpms-rpc#919): nil when any is not the patient's, with only that read
    # sent; nil, with nothing sent, for no orders, or a DFN, location,
    # nature, id or flag that is not one. A reply off the routine's layout
    # raises Client::RpcError.
    def copies_to_print(dfn, location_ien, orders, nature: "E")
      return nil unless orders.is_a?(Hash) && !orders.empty? && nature.to_s.match?(/\A[A-Z]{1,3}\z/)
      return nil unless strict_positive_id?(dfn.to_s) && strict_positive_id?(location_ien.to_s)
      return nil unless orders.all? { |id, flag| id.to_s.match?(ORDER_ID) && PRINT_FLAGS.key?(flag) }

      listed = patients_orders(dfn)
      return nil unless orders.keys.all? { |id| listed.include?(id.to_s.to_i) }

      list = orders.each_with_index.to_h { |(id, flag), i| [ (i + 1).to_s, "#{id}^#{PRINT_FLAGS[flag]}" ] }
      lines = DataMapper.order_print_device_info.lines!(location_ien.to_s, nature.to_s, list)
      { copies: print_copies(lines.shift.to_s), orders: lines.map { |line| print_order(line) } }
    end
    shape :copies_to_print, resource: "orders", verb: "GET", path: "/patients/{dfn}/orders/locations/{location_ien}/copies-to-print"

    # The text of each order check a dialog shows as it opens for the
    # patient, by the filler it orders for (LR, PSO, PSI, RA, ...): ORWDXC
    # DISPLAY (DISPLAY^ORWDXC -> EN^ORKCHK in DISPLAY mode), in OR CPRS GUI
    # CHART. [] when none fires, as when order checking is disabled.
    #
    #   display_checks(dfn, "PSO") => ["Patient >65. Renal Results: <Results Not Found>"]
    #
    # nil, with nothing sent, for a DFN or filler id that is not one.
    def display_checks(dfn, filler_id)
      return nil unless strict_positive_id?(dfn.to_s) && canonical_filler_id?(filler_id)

      DataMapper.order_display_checks.lines!(dfn.to_s, filler_id).map(&:strip)
    end
    shape :display_checks, resource: "orders", verb: "GET", path: "/patients/{dfn}/orders/display-checks"

    # ORDER CHECK clinical danger levels, as CHK2LST answers them.
    CHECK_DANGER = { "1" => :high, "2" => :moderate, "3" => :low }.freeze

    # The order checks the signing dialog shows as it releases the
    # patient's new orders: ORWDXC SESSION (SESSION^ORWDXC ->
    # SESSION^ORCHECK), in OR CPRS GUI CHART.
    #
    #   session_checks(dfn, ["12;1"])
    #   => [{ order_id: "12;1", check_ien: 23, danger: :high, text: "..." }, ...]
    #
    # +order_ids+ are ORDER (#100) ids, IFN or IFN;ACT; an IFN alone is sent
    # as IFN;1, the new order. The routine checks each new order that is
    # still unreleased or delayed (STATUS 11 or 10) and skips the rest; []
    # when no check fires, as when order checking is disabled. +check_ien+
    # is the ORDER CHECKS (#100.8) entry.
    #
    # It takes the orders alone, so this asks only about orders on the
    # patient's list (patients_orders; rpms-rpc#919): nil when any is not
    # the patient's, with only that read sent; nil, with nothing sent, for
    # no ids, or a DFN or id that is not one. A row off CHK2LST's layout
    # raises Client::RpcError.
    def session_checks(dfn, order_ids)
      ids = Array(order_ids).map(&:to_s)
      return nil if ids.empty? || !ids.all? { |id| id.match?(ORDER_ID) } || !strict_positive_id?(dfn.to_s)

      listed = patients_orders(dfn)
      return nil unless ids.all? { |id| listed.include?(id.to_i) }

      list = ids.each_with_index.to_h { |id, i| [ (i + 1).to_s, id.include?(";") ? id : "#{id};1" ] }
      DataMapper.order_session_checks.lines!(dfn.to_s, list).map { |line| session_check(line) }
    end
    shape :session_checks, resource: "orders", verb: "GET", path: "/patients/{dfn}/orders/session-checks"


    # The fields of each order named, as the Orders tab refreshes a list:
    # ORWORR GET4LST (GET4V11^ORWORR -> GETFLDS). +order_ids+ are ORDER
    # (#100) IENs, or "IFN;ACT" for one action.
    #
    #   summaries(order_ids)
    #   => [{ order_id:, display_group_ien:, ordered_at:, start_at:, stop_at:, status_ien:,
    #         signature_status:, provider_duz:, provider:, flagged:, location:, location_ien:,
    #         text: [lines] }, ...]
    #
    # Each order is a "~IFN;ACT^Grp^OrdTm^Strt^Stop^Sts^Sig^Nrs^Clk^PrvID^
    # PrvNam^Act^Flagged^...^LOC" header (LOC "NAME:IEN") then its "t" text
    # lines (trailing blank ones dropped); an order not on file answers a
    # header with only its id. Lines that are neither raise Client::RpcError.
    #
    #   summaries(dfn, order_ids)
    #
    # The patient's orders only (rpms-rpc#919): summaries lists the patient's
    # orders first (patients_orders, ORWORR AGET under every filter) and sends
    # ORWORR GET4LST only when every id names one of them; nil for any other,
    # with only the list sent. [], with nothing sent, for no ids, an id that
    # is not an IEN or IFN;ACT, or a DFN that is not a positive integer.
    def summaries(dfn, order_ids)
      ids = Array(order_ids).map(&:to_s)
      return [] if ids.empty? || !ids.all? { |id| id.match?(/\A[1-9]\d*(;[1-9]\d*)?\z/) } || !strict_positive_id?(dfn.to_s)

      listed = patients_orders(dfn)
      return nil unless ids.all? { |id| listed.include?(id.split(";").first.to_i) }

      list = ids.each_with_index.to_h { |id, i| [ (i + 1).to_s, id ] }
      DataMapper.order_details.lines!("", "", list).each_with_object([]) do |line, orders|
        if line.start_with?("~")
          orders << details_header(line.delete_prefix("~").split("^", -1))
        elsif line.start_with?("t") && orders.last
          orders.last[:text] << line.delete_prefix("t")
        else
          raise Client::RpcError, "ORWORR GET4LST answered #{line.inspect}"
        end
      end.each { |order| order[:text].pop while order[:text].last&.strip&.empty? }
    end
    shape :summaries, resource: "orders", verb: "GET", path: "/patients/{dfn}/orders/summaries"

    # The clinical indications an order may name for a patient's visit,
    # from the patient's problems with a SNOMED CT concept: ORWDXIHS
    # CLININD (CLININD^ORWDXIHS -> SNOMED). A problem the visit addresses
    # comes first as :visit_diagnosis with the visit's POV code; the other
    # active, chronic, episodic, sub-acute, routine and administrative
    # problems follow as :problem_list.
    #
    #   clinical_indications(dfn, visit_ien: nil, orderable_ien: nil)
    #   => [{ name:, source:, icd:, problem_ien:, snomed: }, ...]
    #
    # Row: NARRATIVE ^ POV|PL ^ ICD ^ PROBLEM IEN ^ CONCEPT ID. A -N^text
    # reply raises Client::RpcError.
    def clinical_indications(dfn, visit_ien: nil, orderable_ien: nil)
      return [] unless strict_positive_id?(dfn)
      return [] unless [ visit_ien, orderable_ien ].all? { |v| v.nil? || strict_positive_id?(v) }

      DataMapper.order_clinical_indications.lines!(dfn.to_s, visit_ien.to_s, orderable_ien.to_s, "").map do |line|
        name, source, icd, problem, concept = line.split("^", -1)
        raise Client::RpcError, "ORWDXIHS CLININD answered #{line.inspect}" unless %w[POV PL].include?(source)

        { name: name.to_s.strip, source: source == "POV" ? :visit_diagnosis : :problem_list, icd: icd.to_s.empty? ? nil : icd,
          problem_ien: strict_positive_id?(problem) ? problem.to_i : nil, snomed: concept.to_s.empty? ? nil : concept }
      end
    end
    shape :clinical_indications, resource: "orders", verb: "GET", path: "/patients/{dfn}/orders/clinical-indications"

    # Result text for a single order. Returns the raw text blob or nil
    # if the order is unknown / has no result.
    #
    # Formals: RESULT(REF,DFN,ORID,ID) (ORWOR.m:29-34): DFN builds the
    # patient variable pointer, and ORDERS^ORCXPND1 reads ID as the file
    # 100 IEN (ORCXPND1.m:91). The order IEN fills both ORID and ID. An
    # IEN-only frame put the IEN in DFN and died in M on ID (#259).
    #
    # One of the patient's orders only (rpms-rpc#919): result lists the
    # patient's orders first (patients_orders) and reads only an IEN on that
    # list; nil for any other, with only the list sent.
    def result(dfn, order_ien)
      return nil if invalid_id?(dfn) || invalid_id?(order_ien)
      return nil unless patients_order?(dfn, order_ien)

      text = DataMapper.order_result.fetch_text(dfn.to_s, order_ien.to_s, order_ien.to_s)
      return nil if blank?(text)

      text
    end
    shape :result, resource: "orders", verb: "GET", path: "/patients/{dfn}/orders/{order_ien}/result"

    # Result history report for an order: the formatted text ORDHIST^ORWOR2
    # writes, or nil when the order is unknown or nothing came back.
    # Formals: RESHIST(REF,DFN,ORID,ID) (ORWOR.m:36), the same as RESULT, so
    # the order IEN fills ORID and ID (ORWOR2.m:7 reads +ID).
    #
    # One of the patient's orders only, as result (rpms-rpc#919).
    def result_history(dfn, order_ien)
      return nil if invalid_id?(dfn) || invalid_id?(order_ien)
      return nil unless patients_order?(dfn, order_ien)

      text = DataMapper.order_result_history.fetch_text(dfn.to_s, order_ien.to_s, order_ien.to_s)
      return nil if blank?(text)

      text
    end
    shape :result_history, resource: "orders", verb: "GET", path: "/patients/{dfn}/orders/{order_ien}/result-history"

    # The activity of an order: for each action on it, the lines ACT^ORQ20
    # writes (when and by whom it was entered, its text, nature, signature
    # and release). nil for an invalid IEN or when nothing came back.
    #
    # ACTXT(ORY,ORIFN) (ORWOR.m:139) takes one actual, ORIFN, read as
    # IFN;ACT: it lists the actions after ACT, and stops at the first
    # subscript that is not positive (ORWOR.m:142-144). A bare IFN starts
    # $O at "" and meets the multiple's 0 header first, so it lists nothing;
    # IFN;0 lists every action. Sending a second actual died in M
    # (ACTLSTTOOLONG, #823).
    #
    #   action_text(dfn, order_ien)
    #
    # One of the patient's orders only (rpms-rpc#919): action_text lists the
    # patient's orders first (patients_orders) and reads only an IEN on that
    # list; nil for any other, with only the list sent.
    def action_text(dfn, order_ien)
      return nil unless strict_positive_id?(order_ien) && strict_positive_id?(dfn)
      return nil unless patients_order?(dfn, order_ien)

      text = DataMapper.order_action_text.fetch_text("#{order_ien.to_i};0")
      return nil if blank?(text)

      text
    end
    shape :action_text, resource: "orders", verb: "GET", path: "/patients/{dfn}/orders/{order_ien}/action-text"

    # The date/time (Time) from which to search for expired orders: NOW
    # less the ORWOR EXPIRED ORDERS hours. EXPIRED(ORY) takes no parameter
    # and says nothing about any one order (ORWOR.m:147-150). nil when
    # nothing came back.
    def expired_search_start
      DataMapper.order_expired.fetch_scalar
    end
    shape :expired_search_start, resource: "orders", verb: "GET", path: "/orders/expired-search-start"

    # Order sheets for a patient (current view, admit/transfer/discharge
    # delayed-order events). Each row:
    # { sheet_id: "TYPE;ID", event_type:, event_ref:, label: }
    # (ORWOR.m:97-105). sheet_id is the composite the client sends back.
    def sheets_for_patient(dfn)
      return [] if invalid_id?(dfn)

      Array(DataMapper.order_sheets.fetch_many(dfn.to_s)).map do |row|
        type, ref = row[:sheet_id].to_s.split(";", 2)
        { sheet_id: row[:sheet_id], event_type: type, event_ref: ref, label: row[:label] }
      end
    end
    shape :sheets_for_patient, resource: "orders", verb: "GET", path: "/patients/{dfn}/orders/sheets"

    # The site's active treating specialties (file 45.7), independent of
    # patient: [{ ien:, name: }]. TSALL^ORWOR (ORWOR.m:44-46) lists those,
    # not order sheets, whatever the method's name says.
    def all_sheets
      Array(DataMapper.order_sheets_all.fetch_many)
    end
    shape :all_sheets, resource: "orders", verb: "GET", path: "/orders/all-sheets"

    # File a new order and leave it unsigned. ORWDX SAVE (SAVE^ORWDX) takes
    # the eleven actuals after REC. Formals (FOIA ORWDX.m:80):
    # SAVE(REC,ORVP,ORNP,ORL,DLG,ORDG,ORIT,ORIFN,ORDIALOG,ORDEA,ORAPPT,ORSRC).
    # The BCER release inventory (rpc_signatures.txt of
    # bcer-9.0-20261012-e7923a4-ydb) lists OREVTDF as a 13th formal on RPMS
    # too, as WorldVistA ORWDX.m:52 does. Sending eleven actuals leaves that
    # formal undefined. SAVE does not handle it with $G: WorldVistA declares
    # OREVTDF and never reads it, and CivicActions ORWDX.m:80 does not
    # declare it. The $G in the body is S ORSRC=$G(ORSRC) (WorldVistA
    # ORWDX.m:126, CivicActions ORWDX.m:117), which defaults the empty ORSRC
    # this call sends. ORIFN "" is a new order, so EN^ORCSAVE runs and
    # nothing is released (ORWDX.m:128-130). `responses` is the ORDIALOG
    # list as given: [prompt, instance] => value, and word-processing
    # ["WP", prompt, instance, line, 0] => line text.
    #
    # The reply is GETBYIFN^ORWORR (ORWORR.m:139-150): line 1 is
    # "~IFN;ACT^Grp^OrdTm^Strt^Stop^Sts^...". IFN and ACT are positive
    # canonical integers; Sts is canonical (no leading zero). Text lines are
    # "t"-prefixed (ORWORR.m:169); the "t" is removed and a "+" or "*"
    # marker stays (ORWORR.m:167-168). A "|" line ends the text and the "x"
    # lines after it are dropped (ORWORR.m:170-171). A line before "|" that
    # is not "t"-prefixed is malformed. No order leaves REC empty
    # (ORWDX.m:130, ORWORR.m:133 `I 'IFN Q`). Status other than 11 or 10,
    # and any empty or malformed reply, fails closed.
    #
    #   => { success: true, order_id: "IFN;ACT", ien:, status:, text: }
    #   => { success: false, error:, message: }
    def save(dfn, provider_duz, location, order_dialog, responses, display_group: "", quick_order: "")
      error = save_argument_error(dfn, provider_duz, location, order_dialog, responses,
                                  display_group, quick_order)
      return error if error

      # ORVP, ORNP, ORL, DLG, ORDG, ORIT, ORIFN, ORDIALOG, ORDEA, ORAPPT,
      # ORSRC (FOIA ORWDX.m:80). OREVTDF, the 13th formal, is not sent.
      # ORDG and ORIT go as canonical decimal strings. ORIFN stays ""
      # (ORWDX.m:128).
      raw = RpmsRpc.client.call_rpc(
        "ORWDX SAVE",
        positive_id(dfn),
        positive_id(provider_duz),
        positive_id(location),
        order_dialog,
        optional_ien(display_group),
        optional_ien(quick_order),
        "",
        responses,
        "",
        "",
        ""
      )
      parse_save_reply(raw)
    rescue RpmsRpc::Client::FrameTooLongError => e
      # Refused before the frame is written. e.message names the byte limit
      # and does not include the value.
      save_failure(:frame_too_long, e.message)
    end
    shape :save, resource: "orders", verb: "POST", path: "/patients/{dfn}/orders"

    # Order checks for orderables being accepted.
    #
    # ACCEPT(LST,DFN,FID,STRT,ORL,OIL,ORIFN) (FOIA-RPMS ORWDXC.m:45). Stock
    # VistA adds an unread eighth formal ORREN (WorldVistA ORWDXC.m:23); the
    # seven shared parameters are what is sent. FID is the filler namespace
    # from FILLID^ORWDXC (ORWDXC.m:7-16), spliced into a |-delimited record
    # (WorldVistA ORWDXC.m:38,47). OIL(n) is OIptr^PKG^PkgInfo (ORWDXC.m:46),
    # indexed from 1; the package and PkgInfo are checked as USID^ORWDXC
    # reads them (WorldVistA ORWDXC.m:110-125). ORIFN is the existing order,
    # or "" for a new one. STRT may be empty. DFN, FID, location, and each
    # orderable are checked before any RPC; a bad argument comes back
    # unavailable.
    #
    # Stock ACCEPT adds REMDUPS, FDBDOWN, OPOS, and CHECKIT (WorldVistA
    # ORWDXC.m:52-55,128-154). OPOS writes ^TMP($J,"OC-OPOS",DFN)
    # (WorldVistA ORWDXC.m:53,214-229) and drops the incomplete-checks
    # banner on a later ACCEPT in that broker job. check is a
    # non-idempotent write because of that session write. The same client
    # object remembers a DFN when the raw lines carry the incomplete-checks
    # banner or the remote-checking row, including a reply that fails
    # closed. An empty reply does not. The rescue that records the DFN
    # before re-raising skips RpcRefusedError and RpcNotAvailableError.
    # Those mean the routine never ran, so OPOS did not run. RpcMError,
    # other RpcError, and ParseError still record the DFN. Every error is
    # re-raised. OPOS runs before CHK2LST (ORWDXC.m:53-55), so the banner
    # may already be suppressed when the routine did run. TimeoutError and
    # ConnectionError do not remember the DFN. The incomplete-checks memory
    # follows the client object, so a host must reuse one client object per
    # broker connection. A fresh wrapper per request around a shared connection
    # loses it, and OPOS then hides the banner (ORWDXC.m:53,214-229).
    # Later results for that DFN stay incomplete. The ACCEPT call and the
    # memo update share
    # RpmsRpc.synchronize_wire (one lock order with the client's wire
    # lock; reentrant from inside a host's synchronize_wire sequence),
    # so the memo follows the order the broker ran them. A reconnect on
    # that object over-reports, which errs safe: the new job has forgotten
    # the banner, and this side still refuses to call the checks complete.
    #
    # CHK2LST answers ORID^checkIEN^CDL^text (FOIA ORWDXC.m:138-147, stock
    # WorldVistA ORWDXC.m:128-154). Rows are split on CRLF, a bare CR, or
    # LF, and only those separators are dropped. A row that still contains
    # a control character, or bytes that are not valid UTF-8, fails the
    # whole result closed ("malformed reply"). valid_encoding? is checked
    # before every regex on reply text: match? and split raise
    # ArgumentError on those bytes.
    # check_ien is the ORDER CHECKS (#100.8) pointer, the check type.
    # CHK2LST drops a row whose raw CDL piece is
    # blank (FOIA ORWDXC.m:145, stock :151), so the in-band Order Checking
    # Unavailable rows (ORKCHK.m:20-21) normally never reach the wire; one
    # that does still fails the whole result closed, with reason
    # "order checks unavailable: " plus the server text. An empty reply
    # cannot be told from a failure, so it is unavailable — never "no
    # checks found". Any malformed row fails closed. RpcMError, other
    # RpcError, and ParseError from ACCEPT propagate after the DFN is
    # remembered. RpcRefusedError and RpcNotAvailableError propagate
    # without that memo: the routine never ran, so OPOS did not run.
    # Every error is re-raised. Timeout and connection errors propagate
    # without that memo.
    def check(dfn, filler_id:, location:, items:, start: "", order_id: nil)
      return check_unavailable("invalid patient id") unless strict_positive_id?(dfn)
      return check_unavailable("invalid filler id") unless canonical_filler_id?(filler_id)
      return check_unavailable("invalid location") unless strict_positive_id?(location)

      oil = oil_list(items)
      return check_unavailable(oil) if oil.is_a?(String)

      client = RpmsRpc.client
      # Wire lock, then the memo mutex: the same lock call_rpc takes, so a
      # host already inside synchronize_wire reenters instead of inverting
      # lock order. SESSION_INCOMPLETE stays off the RPC itself.
      RpmsRpc.synchronize_wire do
        reply = client.call_rpc("ORWDXC ACCEPT", dfn.to_s, filler_id.to_s, start.to_s,
                                location.to_s, oil, order_id.to_s)
        parse_accept_reply(reply, client, dfn.to_s)
      rescue RpmsRpc::Client::RpcRefusedError, RpmsRpc::Client::RpcNotAvailableError
        # Subclasses of RpcError, so this clause must come first. The routine
        # never ran, so OPOS did not run. Re-raise without recording the DFN.
        raise
      rescue RpmsRpc::Client::RpcError, RpmsRpc::Client::ParseError
        # RpcMError, other RpcError, and ParseError still record the DFN, then re-raise.
        remember_incomplete_dfn(client, dfn.to_s)
        raise
      end
    end
    shape :check, resource: "orders", verb: "POST", path: "/patients/{dfn}/orders/check"

    # Sign and release orders already on file. ORWU VALIDSIG, then ORWDX
    # SEND (SEND^ORWDX -> SEND1^ORWDX -> EN^ORCSEND; pinned-build
    # ORWDX.m:168-193). Stock VistA only: those two RPCs, no IHS helper
    # and no BEHO or BGO call.
    #
    # Formals SEND(ORWLST,DFN,ORNP,ORL,ES,ORWREC) (ORWDX.m:168-170). ES
    # is the XWB-encrypted signature code. VALIDSIG(ESOK,X)^ORWU takes
    # that one parameter; the user is the session DUZ. ESignature.validate
    # sends it through ValidSignature (DataMapper.tiu_valid_signature).
    # The same ciphertext is sent again as ES. The vuecentric trace
    # reuses the token. Only an exact reply line "1" proceeds to SEND.
    # Exactly "0" is not accepted. Anything else (nil, empty, or other
    # text) does not confirm the signature. The mapper boolean also
    # treats "yes" as true; this call does not.
    #
    # ORWREC is a 1-based list. ORWREC(n)=ORIFN;Action^Signature Sts^
    # Release Sts^Nature (ORWDX.m:170): the order id is IFN;ACT, then
    # ORWSIG^ORWREL^ORWNATR (ORWDX.m:176). ORWSIG=1 selects action ES
    # when DUZ holds the ORES key (CHKACT^ORWDXR, ORWDXR.m:156). ORWREL
    # selects RS (ORWDXR.m:159), or OC when the nature is W
    # (ORWDXR.m:158). CHKACT^ORWDXR (ORWDXR.m:152-163) runs before
    # EN^ORCSEND (ORWDX.m:182, :188). An Array is the 1-based list the
    # broker clients frame (XwbClient#encode_param,
    # CiaClient#rpc_frame_fields).
    #
    # order_ids must be an Array; anything else raises ArgumentError and
    # calls no RPC. An empty order list returns [] and calls nothing.
    # A bad argument rejects every order and calls no RPC. This client
    # calls SEND only when VALIDSIG answers exactly "1". The SEND tag
    # (ORWDX.m:168) does not check that reply. Exactly "0"
    # rejects every order: the electronic signature was not accepted. Any
    # other reply (nil, empty, or other text) rejects every order because
    # the signature could not be confirmed.
    #
    # SEND's reply is one row per order (ORWDX.m:189-193), split on
    # CRLF, a bare CR, or LF. Piece 2 is "R" when released and "S" when
    # ORWSIG'=2. Exactly "RS" is :released. Exactly "S" is :signed (requested as signed, not proven)
    # (signed; this call did not release it). Any other piece 2 is
    # :unknown. An ^E^ row is :unknown: EN^ORCSEND signs before the
    # release action can fail (FOIA ORCSEND.m:11-13, :72-73), so the
    # order may already be signed. ORWERR is code^text; the text after
    # the code stays in the reason, which also says to check the order
    # before retrying. A code with no text does not use the code as the
    # text. A missing row or two rows for one order is :unknown: SEND
    # ran, and the reply does not prove that order.
    #
    # ORWU VALIDSIG raising anything propagates. ORWDX SEND raising
    # RpcNotAvailableError or RpcRefusedError propagates: the release
    # routine did not run. FrameTooLongError and its subclasses
    # propagate the same way: nothing was sent (client.rb #472). Any
    # other StandardError from SEND does not raise, and neither does a
    # StandardError raised while that reply is parsed: SEND has already
    # run. The release request may have been sent, and EN^ORCSEND may
    # have signed before the fault (FOIA ORCSEND.m:11-13, :72-73) so the
    # ORWLST rows (ORWDX.m:189-193) are not in hand. Each requested
    # order is :unknown. A parse error is never :released or :rejected.
    # The reason is "the release request may have been sent but failed
    # (<class>); check the order before retrying", with the error class
    # name only. The message is never copied.
    #
    # Where an error propagates, StandardError is rescued so secrets can
    # be stripped. Secrets are the plaintext signature, the encrypted ES,
    # and each value's String#inspect body without the surrounding
    # quotes. An RpmsRpc::Error whose message and #cause chain contain
    # none of them is re-raised unchanged. Otherwise a new error is
    # raised (cause: nil) with the redacted message: the same class
    # when it is a client error that can be built from a message, and
    # Client::RpcError otherwise. The caller's exception is not rewritten.
    #
    #   => [{ order_id:, status:, reason: }, ...]
    def sign_and_release(dfn, provider_duz, location, order_ids, signature)
      raise ArgumentError, "order_ids must be an Array" unless order_ids.is_a?(Array)
      return [] if order_ids.empty?

      dfn_s = sign_release_canonical_id(dfn)
      provider_s = sign_release_canonical_id(provider_duz)
      location_s = sign_release_canonical_id(location)
      ids = order_ids.map { |id| sign_release_order_id(id) }
      reason = sign_release_argument_error(dfn_s, provider_s, location_s, ids, signature)
      return sign_release_rejected(order_ids, reason) if reason

      # The session-user check, ORWU VALIDSIG, and ORWDX SEND run under
      # the resolved client's own wire lock. SEND1^ORWDX does not use ES
      # and signs as the session DUZ (pinned ORWDX.m:168-193, ORCSEND.m:9).
      # VALIDSIG hashes that session DUZ's code (ORWU.m:103-106).
      # RpmsRpc.client is process-global, so a sign-on that rebinds DUZ
      # between VALIDSIG and SEND would sign as a user whose code was
      # never checked. A client with no #synchronize_wire uses
      # MODULE_WIRE_LOCK, the same fallback RpmsRpc.synchronize_wire uses
      # in that case, without resolving RpmsRpc.client again. ORNP is a
      # SEND formal the SEND1 body does not read; ORCSEND uses it when
      # DC'ing children (ORCSEND.m:87). A provider other than the
      # signed-on DUZ is rejected: the order would be signed by someone
      # else and reported under the provider's name.
      client = RpmsRpc.client
      outcome = nil
      sign_release_hold_wire(client) do
        unless sign_release_session_user?(provider_s, client)
          outcome = sign_release_rejected(order_ids, SIGN_RELEASE_NOT_SESSION_USER)
          next
        end

        encrypted = ValidSignature.encrypt(signature)
        line = sign_release_validsig_line(signature, encrypted, client)
        unless line == "1"
          outcome = sign_release_rejected(order_ids, sign_release_validsig_reason(line))
          next
        end

        outcome = sign_release_send(dfn_s, provider_s, location_s, ids, signature, encrypted, client)
      end
      outcome
    end
    shape :sign_and_release, resource: "orders", verb: "POST", path: "/patients/{dfn}/orders/sign-and-release"

    private

    # GET1^ORWORR1 sets the .1 node to TOT^TXTVW^ORYD (ORWORR1.m:13), and
    # .1 collates before every row, so the first line is never an order.
    def details_header(pieces)
      location, location_ien = pieces[18].to_s.split(":", 2)
      { order_id: pieces[0], display_group_ien: detail_ien(pieces[1]),
        ordered_at: FilemanDateParser.parse_datetime_or_date(pieces[2].to_s),
        start_at: FilemanDateParser.parse_datetime_or_date(pieces[3].to_s),
        stop_at: FilemanDateParser.parse_datetime_or_date(pieces[4].to_s), status_ien: detail_ien(pieces[5]),
        signature_status: pieces[6].to_s.empty? ? nil : pieces[6], provider_duz: detail_ien(pieces[9]),
        provider: pieces[10].to_s.empty? ? nil : pieces[10], flagged: pieces[12] == "1",
        location: location.to_s.empty? ? nil : location, location_ien: detail_ien(location_ien), text: [] }
    end

    def detail_ien(value)
      strict_positive_id?(value) ? value.to_i : nil
    end

    def drop_aget_header(reply)
      return [] if reply.nil? || reply.empty?

      lines = reply.is_a?(String) ? reply.split(/\r?\n/) : Array(reply)
      lines.drop(1)
    end

    # Shared by the other Order reads. to_i accepts a trailing suffix
    # ("8791abc"); those methods keep this. Order.check does not.
    def invalid_id?(value)
      value.nil? || value.to_s.strip.empty? || value.to_i <= 0
    end

    # The ORDER (#100) IENs on the patient's own list: ORWORR AGET under the
    # :all filter and the default display group, as list reads it. The reads
    # that name an order by its IEN (result, result_history, action_text,
    # summaries) read nothing else for an order the list does not give
    # (rpms-rpc#919).
    def patients_orders(dfn) = list(dfn, filter: :all).filter_map { |row| row[:ien] }

    def patients_order?(dfn, order_ien)
      strict_positive_id?(order_ien.to_s) && patients_orders(dfn).include?(order_ien.to_i)
    end

    # DEVINFO's line 0: four prompt flags, then each copy's default device.
    def print_copies(line)
      flags = line.split("^", -1)
      unless flags.size.between?(4, 8) && flags.first(4).all? { |flag| flag.empty? || PRINT_PROMPTS.key?(flag) }
        raise Client::RpcError, RpmsRpc.sanitize_error("ORWD2 DEVINFO answered #{line.inspect}, not its prompt flags")
      end

      PRINT_COPIES.each_with_index.to_h do |copy, i|
        device = flags[i + 4].to_s
        [ copy, { prompt: PRINT_PROMPTS[flags[i]], device: device.empty? ? nil : device } ]
      end
    end

    # DEVINFO's line per order: ORIFN;ACT^chart^label^requisition^service^work, each 1 or empty.
    def print_order(line)
      id, *marks = line.split("^", -1)
      unless id.to_s.match?(ORDER_ID) && marks.size.between?(4, 5) && marks.all? { |mark| [ "", "1" ].include?(mark) }
        raise Client::RpcError, RpmsRpc.sanitize_error("ORWD2 DEVINFO answered #{line.inspect}, not an order's copies")
      end

      chart, label, requisition, service, work = marks
      { order_id: id, chart: chart == "1", label: label == "1", requisition: requisition == "1",
        service: service == "1", work_copy: work == "1" }
    end

    # A CHK2LST row: ORIFN;ACT^CHECK IEN^DANGER LEVEL^TEXT.
    def session_check(line)
      id, check, danger, *text = line.split("^", -1)
      unless id.to_s.match?(ORDER_ID) && strict_positive_id?(check.to_s) && CHECK_DANGER.key?(danger) && !text.empty?
        raise Client::RpcError, RpmsRpc.sanitize_error("ORWDXC SESSION answered #{line.inspect}, not ORIFN;ACT^CHECK^LEVEL^TEXT")
      end

      { order_id: id, check_ien: check.to_i, danger: CHECK_DANGER[danger], text: text.join("^") }
    end


    # ACCEPT DFN and ORL. A positive Integer, or a canonical digit string.
    def strict_positive_id?(value)
      case value
      when Integer
        value > 0
      when String
        value.match?(CANONICAL_ID)
      else
        false
      end
    end

    def canonical_filler_id?(value)
      value.is_a?(String) && value.match?(CANONICAL_FILLER_ID)
    end

    def blank?(value)
      value.nil? || value.to_s.strip.empty?
    end

    def check_unavailable(why)
      CheckResult.unavailable("order checks unavailable: #{why}")
    end

    # Strings pass through as OIL rows. Hashes are OIptr^PKG^PkgInfo
    # (ORWDXC.m:46). The orderable pointer (first ^ piece, or
    # :orderable_item) must be a canonical id: stock ACCEPT skips a
    # non-numeric OIL (WorldVistA ORWDXC.m:35,45) and would still report
    # the other items. The package piece must be present and match
    # CANONICAL_PACKAGE. A package starting with "PS" other than "PSIV"
    # needs a positive-integer PkgInfo; "PSIV" needs PSIV_PKGINFO; any
    # other package takes any PkgInfo. No piece may contain "|", because
    # those pieces are spliced into a |-delimited record (WorldVistA
    # ORWDXC.m:38,47). Returns the rows, or a reason string when the list
    # cannot be sent. String and hash items use the same rules.
    def oil_list(items)
      return "no orderable items" unless items.is_a?(Array) && !items.empty?

      rows = items.map { |item| oil_row(item) }
      return "invalid orderable item" if rows.any?(&:nil?)

      rows
    end

    def oil_row(item)
      case item
      when String
        string_oil_row(item)
      when Hash
        hash_oil_row(item)
      end
    end

    def string_oil_row(item)
      return nil if item.strip.empty?

      pieces = item.split("^", -1)
      return nil unless acceptable_oil_pieces?(pieces)

      item
    end

    def hash_oil_row(item)
      pieces = [
        hash_field(item, :orderable_item),
        hash_field(item, :package),
        hash_field(item, :package_info)
      ]
      return nil unless acceptable_oil_pieces?(pieces)

      pieces.join("^")
    end

    # USID^ORWDXC (WorldVistA ORWDXC.m:110-125). A PS-family package other
    # than PSIV uses ORDRUG=+$P(OIL,U,3); a non-numeric PkgInfo becomes 0
    # and the drug identity is blank. PSIV is "A", "B", or "B;" plus a
    # non-empty volume with neither "|" nor "^" (PSIV_PKGINFO).
    def acceptable_oil_pieces?(pieces)
      return false if pieces.any? { |piece| piece.to_s.include?("|") }
      return false unless pieces[0].to_s.match?(CANONICAL_ID)

      package = pieces[1].to_s
      return false unless package.match?(CANONICAL_PACKAGE)

      # "^" splits the row. A PSIV volume is everything after the package,
      # so a caret inside it is still visible to PSIV_PKGINFO.
      pkginfo = package == "PSIV" ? pieces.drop(2).join("^") : pieces[2].to_s
      acceptable_pkginfo?(package, pkginfo)
    end

    def acceptable_pkginfo?(package, pkginfo)
      if package == "PSIV"
        pkginfo.match?(PSIV_PKGINFO)
      elsif package.start_with?("PS")
        pkginfo.match?(CANONICAL_ID)
      else
        true
      end
    end

    def hash_field(item, key)
      value = item.key?(key) ? item[key] : item[key.to_s]
      value.to_s
    end

    # A control character, or bytes that are not valid UTF-8. match? raises
    # ArgumentError on the latter, so valid_encoding? comes first. The
    # caller fails the reply closed ("malformed reply").
    def unreadable_reply_line?(line)
      text = line.to_s
      return true unless text.valid_encoding?

      text.match?(/[[:cntrl:]]/)
    end

    def parse_accept_reply(reply, client, dfn)
      lines = accept_lines(reply)
      # A control character, or bytes that are not valid UTF-8, left after
      # the line breaks are removed makes the reply unreadable
      # ("malformed reply"), ahead of the empty-reply and Order Checking
      # Unavailable paths. valid_encoding? runs before the control regexp.
      # A banner on those lines is still remembered.
      # CiaClient replaces such bytes with U+FFFD and marks the reply altered
      # (#463): the same unreadable reply.
      controlled = Reply.altered?(reply) || lines.any? { |line| unreadable_reply_line?(line) }
      return check_unavailable("empty reply") if !controlled && blank_reply?(lines)

      rows = lines.map { |line| parse_chk2lst_row(line) }
      reason = controlled ? "malformed reply" : rows.find { |row| row.is_a?(String) }
      if reason || rows.any?(&:nil?)
        remember_incomplete_dfn(client, dfn) if lines.any? { |line| incomplete_raw_line?(line) }
        return check_unavailable(reason || "malformed reply")
      end

      CheckResult.ready(rows, incomplete_reason: apply_session_incomplete(client, dfn, rows))
    end

    # Banner text, or the remote-checking row: check ien 99, or the
    # CHKRMT sentence. An empty line is neither.
    def incomplete_raw_line?(line)
      text = line.to_s
      return true if text.include?(INCOMPLETE_CHECK_TEXT)
      return true if text.include?(REMOTE_ORDER_CHECKING_UNAVAILABLE)
      # The caret split is a regexp scan and raises ArgumentError on
      # bytes that are not valid UTF-8. include? above is not.
      return false unless text.valid_encoding?

      text.split("^", 3)[1] == "99"
    end

    def remember_incomplete_dfn(client, dfn)
      SESSION_INCOMPLETE.synchronize { write_incomplete_dfn(client, dfn) }
    end

    # Nil when this reply is complete. A reply that itself has an
    # incomplete check is remembered for (client, dfn) and names those
    # checks. A later reply for that pair names the earlier report.
    # Read and written under SESSION_INCOMPLETE only. That mutex guards
    # the WeakKeyMap and is never held while calling the RPC; the wire
    # lock is already held by check.
    def apply_session_incomplete(client, dfn, checks)
      SESSION_INCOMPLETE.synchronize do
        if checks.any?(&:incomplete?)
          write_incomplete_dfn(client, dfn)
          incomplete_check_reason(checks)
        elsif SESSION_INCOMPLETE_DFNS[client]&.key?(dfn)
          SESSION_INCOMPLETE_REASON
        end
      end
    end

    # Caller holds SESSION_INCOMPLETE.
    def write_incomplete_dfn(client, dfn)
      noted = SESSION_INCOMPLETE_DFNS[client]
      noted ||= {}
      noted[dfn] = true
      SESSION_INCOMPLETE_DFNS[client] = noted
    end

    def incomplete_check_reason(checks)
      named = checks.select(&:incomplete?).map { |check| "#{check.check_ien} #{check.text}" }
      "incomplete order checks: #{named.join("; ")}"
    end

    def blank_reply?(lines)
      lines.empty? || lines.all? { |line| line.valid_encoding? && line.strip.empty? }
    end

    # YDB writes CHK2LST rows separated by a bare CR. XWB split_response
    # (client.rb) returns that as one String when the reply has no LF, and
    # an Array element can carry the same breaks. Split a String reply, and
    # each Array element, on CRLF, bare CR, or LF. Only those separators
    # are dropped. An empty element is kept: it is a blank row, not a break.
    # A line that is not valid UTF-8 is not split: the regexp raises
    # ArgumentError. It stays one row for the malformed-reply path.
    def accept_lines(reply)
      case reply
      when nil
        []
      when String
        split_reply_rows(reply)
      else
        Array(reply).flat_map { |line| split_reply_rows(line.to_s) }
      end
    end

    def split_reply_rows(text)
      return [ text ] if text.empty? || !text.valid_encoding?

      text.split(/\r\n|\r|\n/)
    end

    # nil is a malformed row (the whole reply then fails closed). A String
    # is the Order Checking Unavailable server text (ORKCHK.m:20-21);
    # the caller prefixes "order checks unavailable: ". CHK2LST drops a
    # blank raw CDL piece before such a row would be sent (FOIA
    # ORWDXC.m:145, stock WorldVistA ORWDXC.m:151); failing closed here
    # is defensive. Check ien 99 is the CHKRMT remote-checking row, a
    # real check, not this sentinel. A control character still in the row
    # after the line breaks are removed is malformed ("malformed reply").
    # Bytes that are not valid UTF-8 are malformed the same way.
    def parse_chk2lst_row(line)
      row = line.to_s
      # valid_encoding? before the control regexp and the caret split.
      return nil if unreadable_reply_line?(row)

      pieces = row.split("^", 4)
      return nil if pieces.length < 4

      order_id, check_ien, cdl, raw_text = pieces
      return raw_text if raw_text.to_s.lstrip.start_with?(ORDER_CHECKING_UNAVAILABLE)

      ien = check_ien.to_s
      return nil unless ien.valid_encoding? && ien.match?(/\A\d+\z/)

      text, extended_key = split_extended_text(raw_text)
      Check.new(
        order_id: order_id.to_s.freeze,
        check_ien: ien.freeze,
        severity: CDL_SEVERITY.fetch(cdl.to_s, :unknown),
        text: text.freeze,
        extended_text_key: extended_key&.freeze
      )
    end

    def split_extended_text(raw)
      text = raw.to_s
      return [ text, nil ] unless text.valid_encoding?

      match = EXTENDED_TEXT.match(text)
      return [ text, nil ] unless match

      [ match[2], match[1] ]
    end

    def save_argument_error(dfn, provider_duz, location, order_dialog, responses, display_group, quick_order)
      return save_failure(:invalid_argument, "dfn must be a positive canonical integer") unless positive_id(dfn)
      return save_failure(:invalid_argument, "provider_duz must be a positive canonical integer") unless positive_id(provider_duz)
      return save_failure(:invalid_argument, "location must be a positive canonical integer") unless positive_id(location)
      return save_failure(:invalid_argument, "order_dialog must be a non-blank dialog name with no caret, control character, or surrounding whitespace") unless dialog_name?(order_dialog)
      return save_failure(:invalid_argument, "display_group must be empty or a positive canonical integer") if optional_ien(display_group).nil?
      return save_failure(:invalid_argument, "quick_order must be empty or a positive canonical integer") if optional_ien(quick_order).nil?
      return save_failure(:invalid_argument, "responses must be a non-empty ORDIALOG list") unless ordialog_responses?(responses)

      value_error = ordialog_value_error(responses)
      return value_error if value_error
      return save_failure(:invalid_argument, "responses has two keys for one ORDIALOG subscript") if duplicate_ordialog_subscript?(responses)

      nil
    end

    # A canonical positive integer: no sign, no whitespace, no leading zero.
    # Returned as the decimal string the broker literal carries.
    def positive_id(value)
      case value
      when Integer
        value.positive? ? value.to_s : nil
      when String
        value.match?(/\A[1-9]\d*\z/) ? value : nil
      end
    end

    # "" or a positive canonical integer, returned as the decimal string
    # the broker literal carries. ORDG and ORIT are compared as IENs
    # (ORWDX.m:103 `K:'ORDG ORDG K:'ORIT ORIT`).
    def optional_ien(value)
      return "" if value == ""

      positive_id(value)
    end

    def dialog_name?(value)
      value.is_a?(String) && !value.empty? && value == value.strip && !wire_unsafe?(value)
    end

    def wire_unsafe?(value)
      value.include?("^") || value.match?(WIRE_CONTROL)
    end

    # ORDIALOG subscripts are two-level [prompt, instance] or the
    # word-processing node ["WP", prompt, instance, line, 0] (the value at
    # the prompt is the pointer ORDIALOG("WP",prompt,instance)).
    def ordialog_responses?(responses)
      responses.is_a?(Hash) && !responses.empty? && responses.each_key.all? { |key| ordialog_key?(key) }
    end

    def ordialog_key?(key)
      return false unless key.is_a?(Array)

      case key.length
      when 2
        integerish?(key[0]) && integerish?(key[1])
      when 5
        key[0] == "WP" && integerish?(key[1]) && integerish?(key[2]) && integerish?(key[3]) && zero_subscript?(key[4])
      else
        false
      end
    end

    # Integer, or a canonical decimal string ("0" or a non-zero digit run).
    def integerish?(value)
      case value
      when Integer then !value.negative?
      when String then value.match?(/\A(?:0|[1-9]\d*)\z/)
      else false
      end
    end

    def zero_subscript?(value)
      value == 0 || value == "0"
    end

    def ordialog_value_error(responses)
      responses.each_value do |value|
        case value
        when Integer
          next
        when String
          if wire_unsafe?(value)
            return save_failure(:invalid_argument, "response value must not contain a caret or a control character")
          end
        else
          return save_failure(:invalid_argument, "response value must be a string or an integer")
        end
      end
      nil
    end

    # LINST^XWBPRS splices the subscript raw into A_"("_X_")" (XWBPRS.m:152-156):
    # a canonic number stays bare, any other level is quoted, and an Array
    # key's levels are joined with commas. Two Ruby keys can land on one node.
    def duplicate_ordialog_subscript?(responses)
      seen = {}
      responses.each_key do |key|
        subscript = ordialog_subscript(key)
        return true if seen[subscript]

        seen[subscript] = true
      end
      false
    end

    def ordialog_subscript(key)
      key.map { |level| ordialog_subscript_level(level) }.join(",")
    end

    def ordialog_subscript_level(level)
      text = level.to_s
      text.match?(/\A-?(0|[1-9]\d*)(\.\d+)?\z/) ? text : %("#{text.gsub('"', '""')}")
    end

    def parse_save_reply(raw)
      lines = save_reply_lines(raw)
      return save_failure(:empty_reply, "ORWDX SAVE returned no order (ORWDX.m:130, ORWORR.m:133)") if lines == :empty
      return save_failure(:malformed_reply, "ORWDX SAVE reply is not a GETFLDS list (ORWORR.m:139)") if lines.nil?

      header = lines.first.to_s
      pieces = header.split("^", -1)
      id = SAVE_HEADER_ID.match(pieces[0].to_s)
      status_text = pieces[5]
      unless id && status_text.to_s.match?(SAVE_STATUS)
        return save_failure(:malformed_reply, "ORWDX SAVE reply is not a GETFLDS order line (ORWORR.m:150)")
      end

      status = status_text.to_i
      unless status == SAVE_STATUS_UNRELEASED || status == SAVE_STATUS_DELAYED
        name = SAVE_STATUS_NAMES.fetch(status, status.to_s)
        return save_failure(:released, "order status #{status} (#{name}) is not unreleased or delayed (ORWORR.m:150)")
      end

      text = save_order_text(lines.drop(1))
      return save_failure(:malformed_reply, "ORWDX SAVE order text is not t-prefixed (ORWORR.m:169)") if text.nil?

      {
        success: true,
        order_id: "#{id[1]};#{id[2]}",
        ien: id[1].to_i,
        status: status,
        text: text
      }
    end

    # GETFLDS prefixes each order-text line with "t" (ORWORR.m:169) after
    # it may have marked the first line "+" or "*" (ORWORR.m:167-168).
    # "|" ends the text; lines after it ("x" PKI XML, ORWORR.m:170-171)
    # are dropped. A line before "|" without the "t" is not order text.
    def save_order_text(lines)
      text = []
      lines.each do |line|
        row = line.to_s
        break if row == "|"
        return nil unless row.start_with?("t")

        text << row[1..]
      end
      text
    end

    # nil, "" and [] are the empty REC (ORWDX.m:130). A one-element list of
    # a blank line is that same empty string once a transport has boxed it.
    # Anything else that is not a line list is malformed, never a success.
    # Client#split_response chomps the trailing newline, so a trailing
    # empty element is not a line. An empty element between lines stays.
    def save_reply_lines(raw)
      lines = case raw
      when nil
        return :empty
      when String
        return :empty if raw.empty?

        raw.split(/\r?\n/, -1)
      when Array
        raw.dup
      else
        return nil
      end
      lines.pop while lines.last == ""
      return :empty if lines.empty? || lines.all? { |line| line.nil? || line.to_s.strip.empty? }

      lines
    end

    def save_failure(error, message)
      { success: false, error: error, message: message }
    end

    # match? raises ArgumentError when the string is not valid UTF-8.
    # That is a bad id, not a broker call.
    def sign_release_canonical_id(value)
      positive_id(value)
    rescue ArgumentError
      nil
    end

    def sign_release_order_id(value)
      return nil unless value.is_a?(String) && value.valid_encoding?
      return nil unless value.match?(ORDER_ACTION_ID)

      value
    end

    def sign_release_argument_error(dfn_s, provider_s, location_s, ids, signature)
      unless signature.is_a?(String) && signature.valid_encoding? && !signature.strip.empty?
        return "invalid signature"
      end
      return "invalid patient id" unless dfn_s
      return "invalid provider duz" unless provider_s
      return "invalid location" unless location_s
      return "invalid order id" if ids.any?(&:nil?)
      return "duplicate order id" if ids.uniq.length != ids.length

      nil
    end

    # The resolved client's own wire lock. A client that does not define
    # #synchronize_wire takes MODULE_WIRE_LOCK, the same object
    # RpmsRpc.synchronize_wire uses in that case (core.rb). The fallback
    # does not read RpmsRpc.client.
    def sign_release_hold_wire(client, &block)
      return client.synchronize_wire(&block) if client.respond_to?(:synchronize_wire)

      MODULE_WIRE_LOCK.synchronize(&block)
    end

    # The client must name its signed-on DUZ and it must be the provider. A
    # client that cannot say who is signed on is rejected, never assumed.
    # `client` is the object sign_and_release resolved once for this call.
    def sign_release_session_user?(provider_s, client)
      client.respond_to?(:duz) && client.duz.to_s.strip == provider_s
    end

    def sign_release_rejected(order_ids, reason)
      order_ids.map do |id|
        { order_id: id.is_a?(String) ? id : id.to_s, status: :rejected, reason: reason }
      end
    end

    # ORWU VALIDSIG. Any StandardError propagates, redacted when the
    # message or a #cause carries the signature. SEND is not reached.
    def sign_release_validsig_line(signature, encrypted, client)
      ValidSignature.line_for(encrypted, client: client)
    rescue StandardError => error
      sign_release_reraise(error, signature, encrypted)
    end

    # Exactly "0" was checked and refused. Anything else was not the
    # success token and was not that refusal, so it is unconfirmed.
    def sign_release_validsig_reason(line)
      return SIGN_RELEASE_REFUSED if line == "0"

      SIGN_RELEASE_UNCONFIRMED
    end

    # ORWDX SEND (ORWDX.m:168-193). RpcNotAvailableError, RpcRefusedError,
    # and FrameTooLongError (and its subclasses) propagate from the SEND
    # call itself: the first two mean the routine never ran, and
    # FrameTooLongError means nothing was sent (client.rb #472). They are
    # rescued only to be redacted and re-raised, not turned into :unknown.
    # Any other StandardError from that call, or from parsing the reply
    # after it returns, is one :unknown row per order. The release request
    # may have been sent and the reply rows (ORWDX.m:189-193) are not in
    # hand. A parse error is never :released or :rejected.
    def sign_release_send(dfn, provider, location, ids, signature, encrypted, client)
      raw = client.call_rpc(
        "ORWDX SEND",
        dfn,
        provider,
        location,
        encrypted,
        ids.map { |id| "#{id}^#{SIGN_RELEASE_ORWREC}" }
      )
      sign_release_scrub(parse_sign_release_reply(ids, raw), signature, encrypted)
    rescue RpmsRpc::Client::RpcNotAvailableError, RpmsRpc::Client::RpcRefusedError,
           RpmsRpc::Client::FrameTooLongError => error
      # These three propagate from the SEND call. The clause is first
      # because RpcNotAvailableError and RpcRefusedError are RpcError
      # subclasses, and FrameTooLongError's subclasses must not fall
      # through to :unknown. The parse runs only after call_rpc returns,
      # so it cannot swallow one of these raises from SEND.
      sign_release_reraise(error, signature, encrypted)
    rescue StandardError => error
      sign_release_sent_failed(ids, error)
    end

    # The class name only (RpcError, not the message). The message can
    # carry the plaintext signature or the encrypted ES. The release
    # request may have been sent; the reply rows are not in hand.
    def sign_release_sent_failed(order_ids, error)
      name = error.class.name.to_s.split("::").last.to_s
      reason = "the release request may have been sent but failed (#{name}); check the order before retrying"
      order_ids.map { |id| { order_id: id, status: :unknown, reason: reason } }
    end

    # An RpmsRpc::Error whose message and #cause chain do not contain
    # the signature is the same object. Called from a rescue, so a bare
    # raise re-raises that exception ($!). Naming the variable would be
    # a raise RaiseHierarchyTest cannot resolve. Otherwise a new error
    # is raised (cause: nil) with the redacted message. The caller's
    # exception is left as it was.
    def sign_release_reraise(error, signature, encrypted)
      secrets = sign_release_secrets(signature, encrypted)
      raise if error.is_a?(RpmsRpc::Error) && !sign_release_mentions?(error, secrets)

      sign_release_raise_redacted(error, sign_release_redact(sign_release_message(error), secrets))
    end

    # Plaintext, the wire ciphertext, and each value's String#inspect
    # body with the surrounding quotes removed. Longer values first, so
    # a shorter secret inside a longer one is not cut apart.
    def sign_release_secrets(plaintext, encrypted)
      secrets = []
      [ plaintext, encrypted ].each do |value|
        next unless value.is_a?(String) && !value.empty?

        secrets << value
        body = value.inspect[1..-2]
        secrets << body if body.is_a?(String) && !body.empty?
      end
      secrets.uniq.sort_by { |secret| -secret.bytesize }
    end

    # True when this message, or any message along #cause, contains a
    # secret. Object ids stop a cause cycle from spinning.
    def sign_release_mentions?(error, secrets)
      return false if secrets.empty?

      seen = {}
      current = error
      while current.is_a?(Exception) && !seen[current.object_id]
        seen[current.object_id] = true
        return true if sign_release_text_mentions?(sign_release_message(current), secrets)

        current = current.cause
      end
      false
    end

    def sign_release_message(error)
      message = error.message
      message.is_a?(String) ? message : message.to_s
    end

    def sign_release_text_mentions?(text, secrets)
      return false unless text.is_a?(String)

      secrets.any? do |secret|
        needle = sign_release_needle(secret, text)
        needle && text.include?(needle)
      end
    end

    # dup before force_encoding: the secret may be the caller's string,
    # and a frozen exception's message must not be rewritten in place.
    def sign_release_needle(secret, text)
      needle = secret.dup
      needle.force_encoding(text.encoding)
      return nil unless needle.valid_encoding?

      needle
    end

    def sign_release_redact(message, secrets)
      return message unless message.is_a?(String)
      return message if secrets.empty?

      secrets.reduce(message) do |text, secret|
        needle = sign_release_needle(secret, text)
        next text unless needle

        text.gsub(needle, "[redacted]")
      end
    end

    def sign_release_scrub(rows, plaintext, encrypted)
      secrets = sign_release_secrets(plaintext, encrypted)
      rows.each do |row|
        next unless row[:reason].is_a?(String)

        row[:reason] = sign_release_redact(row[:reason], secrets)
      end
      rows
    end

    # cause: nil so this rescue does not attach the original message.
    # Each raise names its class: RaiseHierarchyTest resolves a constant,
    # not error.class. A client error this method names is built again
    # from the redacted message. Anything else (a non-gem error, a frozen
    # error whose class cannot be built from a message) is Client::RpcError.
    # A new error is allocated, so raising cannot raise FrozenError, and
    # the caller's exception is left as it was.
    def sign_release_raise_redacted(error, cleaned)
      cleaned = cleaned.dup
      backtrace = error.backtrace&.dup
      error_class = error.class

      raise Client::AuthenticationError, cleaned, backtrace, cause: nil if defined?(Client::AuthenticationError) && error_class == Client::AuthenticationError
      raise Client::ConnectionError, cleaned, backtrace, cause: nil if defined?(Client::ConnectionError) && error_class == Client::ConnectionError
      raise Client::CredentialError, cleaned, backtrace, cause: nil if defined?(Client::CredentialError) && error_class == Client::CredentialError
      raise Client::FrameTooLongError, cleaned, backtrace, cause: nil if defined?(Client::FrameTooLongError) && error_class == Client::FrameTooLongError
      raise Client::ParseError, cleaned, backtrace, cause: nil if defined?(Client::ParseError) && error_class == Client::ParseError
      raise Client::RpcError, cleaned, backtrace, cause: nil if defined?(Client::RpcError) && error_class == Client::RpcError
      raise Client::RpcMError, cleaned, backtrace, cause: nil if defined?(Client::RpcMError) && error_class == Client::RpcMError
      raise Client::RpcNotAvailableError, cleaned, backtrace, cause: nil if defined?(Client::RpcNotAvailableError) && error_class == Client::RpcNotAvailableError
      raise Client::RpcRefusedError, cleaned, backtrace, cause: nil if defined?(Client::RpcRefusedError) && error_class == Client::RpcRefusedError
      raise Client::RpcTimeoutError, cleaned, backtrace, cause: nil if defined?(Client::RpcTimeoutError) && error_class == Client::RpcTimeoutError
      raise Client::TimeoutError, cleaned, backtrace, cause: nil if defined?(Client::TimeoutError) && error_class == Client::TimeoutError
      raise NotConfiguredError, cleaned, backtrace, cause: nil if defined?(NotConfiguredError) && error_class == NotConfiguredError
      raise ParameterEncoder::ParameterTooLongError, cleaned, backtrace, cause: nil if defined?(ParameterEncoder::ParameterTooLongError) && error_class == ParameterEncoder::ParameterTooLongError
      raise BmxClient::RequestTooLongError, cleaned, backtrace, cause: nil if defined?(BmxClient::RequestTooLongError) && error_class == BmxClient::RequestTooLongError
      raise XwbClient::LpackTooLongError, cleaned, backtrace, cause: nil if defined?(XwbClient::LpackTooLongError) && error_class == XwbClient::LpackTooLongError
      raise XwbClient::SpackTooLongError, cleaned, backtrace, cause: nil if defined?(XwbClient::SpackTooLongError) && error_class == XwbClient::SpackTooLongError

      raise Client::RpcError, cleaned, backtrace, cause: nil
    end

    # CRLF, a bare CR, or LF, the same breaks accept_lines drops. A blank
    # row is not an order. Anything that is not a String or an Array did
    # not come back as ORWLST lines, so it proves nothing.
    def sign_release_lines(raw)
      rows = case raw
      when nil then []
      when String then split_reply_rows(raw)
      when Array then raw.flat_map { |line| split_reply_rows(line.to_s) }
      else []
      end
      rows.reject { |line| line.nil? || line.empty? }
    end

    def parse_sign_release_reply(order_ids, raw)
      grouped = {}
      sign_release_lines(raw).each do |line|
        pieces = line.split("^", 4)
        (grouped[pieces[0]] ||= []) << pieces
      end
      order_ids.map { |id| sign_release_one(id, grouped[id]) }
    end

    # Piece 2 (ORWDX.m:189-193) is "R" when released and "S" when
    # ORWSIG'=2. Exactly "RS" was released. Exactly "S" was signed as requested, not proven; this
    # call did not release it. ^E^ is ORWERR (code^text). The reason
    # keeps the text after the code. A code with no text does not use
    # the code as the text. EN^ORCSEND signs before the release action
    # can fail (FOIA ORCSEND.m:11-13, :72-73), so that row is :unknown.
    # Two rows, or none, do not prove the outcome.
    def sign_release_one(id, rows)
      return sign_release_unknown(id) unless rows&.length == 1

      pieces = rows[0]
      token = pieces[1].to_s
      return sign_release_e_row(id, pieces) if token == "E"
      return { order_id: id, status: :released, reason: nil } if token == "RS"
      return { order_id: id, status: :signed, reason: SIGN_RELEASE_SIGNED } if token == "S"

      sign_release_unknown(id)
    end

    # Piece 3 is ORWERR's code. Piece 4 is its text. A missing or empty
    # text is not the code: the reason is the generic sentence.
    def sign_release_e_row(id, pieces)
      text = pieces[3].to_s
      reason = text.empty? ? SIGN_RELEASE_MAYBE_SIGNED : "#{text}; #{SIGN_RELEASE_MAYBE_SIGNED}"
      { order_id: id, status: :unknown, reason: reason }
    end

    def sign_release_unknown(id)
      { order_id: id, status: :unknown, reason: SIGN_RELEASE_UNKNOWN }
    end
  end
end
