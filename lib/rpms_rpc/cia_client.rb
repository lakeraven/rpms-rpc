# frozen_string_literal: true

require "ipaddr"
require "rpms_rpc/client"
require "rpms_rpc/fileman_date_parser"

module RpmsRpc
  # IHS **CIA** broker client — the `{CIA}` protocol served by CIANBLIS, which VueCentric /
  # RPMS-EHR speak. (The stock XWB `[XWB]1130` / XWBTCPM protocol is RpmsRpc::XwbClient; the
  # IHS BMX `{BMX}` protocol is RpmsRpc::BmxClient. Pick one with RpmsRpc.client_for.)
  #
  # DRY: everything shared lives in Client — the XUSRB1 cipher (`xwb_encrypt`), credential
  # resolution (`resolve_credentials`), the socket lifecycle (`open_socket`/`reset_connection`),
  # and the read loop (`read_until_raw`). This subclass adds only what is CIA-specific: the
  # `{CIA}` + EOD framing, the CIA length prefix, and the CIANBRPC AUTH sign-on.
  class CiaClient < Client
    # End-of-array sentinel for GLOBAL ARRAY (return type 4) replies — the
    # AGG registration RPCs (ADD^AGGPTADD etc.). Such a reply is a $C(30)
    # (RS)-separated series of typed records that ends with $C(31) (US)
    # before the frame's trailing EOD. RS used to equal our EOD (\x1e), so the
    # default read_until_raw(EOD) truncated the reply at the header row; #241
    # moved the terminator to \x7f and that collision is gone.
    # #call_rpc_global_array still reads to the US sentinel, because framing on
    # the sentinel is correct by construction rather than by the terminator
    # happening not to collide. Wire contract + capture provenance: RpmsRpc::Agg.
    AGG_ARRAY_END = "\x1f"

    # Context option bound by sign-on. AUTH^CIANBRPC takes the application ID
    # — the context option — as P1 and saves it as the session's AID
    # (CIANBRPC.m:22,27,62); ACTR^CIANBACT falls back to that AID when a frame
    # carries no CTX field (CIANBACT.m:49-51). So this is the option every RPC
    # is gated against until something binds another one.
    #
    # CIAV VUECENTRIC, because that is what VueCentric signs on under: the
    # clinical client this gem sits beside, captured server-side from the CIA
    # activity log on bcer-9.0-20260921-134e4f1-ydb (2026-09-23; cloud-rpms#55).
    # Its RPC multiple carries 1,723 RPCs, including the identity reads. The
    # previous value, CIANB MAIN MENU, carries one, so a user without XUPROGMODE
    # was denied everything but the CIANB* routines (ACTR exempts those,
    # CIANBACT.m:49). XUPROGMODE skips the check, which is why SYS123 never
    # showed it. Verified live as PROV123 (no XUPROGMODE): CIAVCXUS VIMINFO is
    # denied under CIANB MAIN MENU and answered under CIAV VUECENTRIC.
    SIGNON_CONTEXT = "CIAV VUECENTRIC"

    # The UCI (namespace) the connect asks the broker to run in: empty, which
    # means "the namespace you are already in". ACTC^CIANBACT reads it as
    # UCI=$G(CIA("UCI"),Y) and an empty one becomes Y, the listener's own UCI
    # from UCI^%ZOSV (CIANBACT.m:9-11), so it never reaches the UCICHECK that
    # validates a named one (CIANBACT.m:12). That answers on every engine: a
    # broker listens in the namespace RPMS is installed in. A named UCI is
    # checked and switched to, and one the engine does not know closes the
    # connect (rpms-rpc#572: "VEH,EXTERNAL", the old default, on a broker whose
    # namespace is RPMS). Set RPMS_UCI only to run in a namespace other than
    # the broker's own.
    DEFAULT_UCI = ""

    def default_port = 9100

    # Open the socket and perform the {CIA} connect handshake.
    # Synchronized: a reconnect that replaces @socket while another caller is
    # mid-read hands that caller a stream it never wrote to.
    def connect(host = @host, port = @port)
      synchronize_wire do
        open_socket(host, port) # base: sets @socket, raises ConnectionError on failure
        @seq = 0
        @session_uid = nil
        reset_context # a new session starts on whatever sign-on binds
        @uci = ENV.fetch("RPMS_UCI", DEFAULT_UCI)
        reply = begin
          exchange("C", pk("VER"), pk(""), pk("2.0"),
            pk("LP"), pk(""), pk(port.to_s),
            pk("UCI"), pk(""), pk(@uci), require_connection: false)
        rescue TimeoutError
          raise
        rescue ConnectionError => e
          # The broker hanging up on the connect frame is what an unknown UCI
          # looks like from here; say so, or the caller is left reading socket code.
          hint = if ENV.key?("RPMS_UCI")
            "check the UCI: RPMS_UCI=#{@uci.inspect} must name the broker's namespace, or be unset to use the broker's own"
          else
            "UCI: the broker's own namespace"
          end
          # The hint is not sanitized: the UCI is the operator's own setting, and
          # "VEH,EXTERNAL" has the shape of a patient name to the PHI filter.
          raise ConnectionError, "CIA broker closed the connect (#{RpmsRpc.sanitize_error(e.message)}); #{hint}"
        end
        raise ConnectionError, RpmsRpc.sanitize_error("CIA broker did not answer connect") if reply.empty?

        @connected = true
      rescue StandardError
        # A failed handshake (empty reply, timeout, write error) must not leak
        # the open socket or leave a half-initialized client behind a retry.
        reset_connection # base: close socket, defined disconnected state
        raise
      end
    end

    # Sign on via CIANBRPC AUTH with a client-side-encrypted access;verify (AVC).
    #
    # AUTH^CIANBRPC reply shape (lines are CR+LF separated, after the 1-byte
    # sequence echo and \x00 ack): line 1 = status code ("0" = success),
    # line 2 = session params "UID^netname^sitename", lines 3+ = greeting.
    # The reply carries the broker-assigned session UID but NOT the DUZ; the
    # broker saves DUZ into the session environment at sign-on, and it is
    # asked for with CIAVCXUS VIMINFO, as VueCentric does (see #signon_identity).
    #
    # A first sign-on MUST request session UID 0. AUTH^CIANBRPC branches on the
    # UID param (CIANBRPC.m:47-60): a non-zero UID is a RECONNECT to that session
    # and, when its stored DUZ does not match, CHK(27,4,UID) fails with
    # "reconnection attempt for session #1 has failed. The session was
    # authenticated for a different user.", zeroes DUZ and binds NO context
    # (CIANBRPC.m:52); UID 0 takes the else-branch that ALLOCATES a fresh session
    # (CIANBRPC.m:58-59, CIA("UID")=$$UID^CIANBUTL) and returns it in DATA(1)
    # piece 1. The client then adopts that broker-assigned UID (below) and
    # carries it on every later frame — without it, gated RPCs return "Access
    # denied for remote procedure."
    #
    # The division (DUZ(2)) is then bound explicitly, as VueCentric does: see
    # #bind_division. Pass division: (an INSTITUTION #4 IEN the user may sign
    # on to) to choose another of the user's divisions than DIVGET's default.
    #
    # Who is calling, as AUTH^CIANBRPC takes it (AUTH(DATA,AID,WID,SID,AVC,WIP)):
    #   application:    AID, the OPTION (#19) the session runs as. RPMS refuses
    #                   the sign-on when it does not exist or is out of order or
    #                   locked (OPTCHK^CIANBUTL), and binds it as the session's
    #                   default context. Default SIGNON_CONTEXT.
    #   workstation:    WID, free text saved in the CIA session (RPMS keeps 40
    #                   characters). Name the application and the session it
    #                   serves, e.g. "lakeraven-ehr 3f9a".
    #   workstation_ip: WIP, the address of the person signing on. RPMS writes
    #                   it to the sign-on log's IPV4 ADDRESS (#3.081 field 11).
    #                   A web host passes the browser's address, not its own.
    # SID (Windows single sign-on) is never sent.
    def authenticate(access_code = nil, verify_code = nil, division: nil, application: SIGNON_CONTEXT,
                     workstation: nil, workstation_ip: nil, **)
      raise ConnectionError, "Not connected" unless connected?

      ac, vc = resolve_credentials(access_code, verify_code) # base
      avc = xwb_encrypt("#{ac};#{vc}") # base cipher — matches ENCRYP^XUSRB1
      caller = signon_caller(application, workstation, workstation_ip)

      # AUTH and the CIAVCXUS VIMINFO that reads back the DUZ are one
      # indivisible sequence. VIMINFO answers for whoever this broker
      # process is signed on as RIGHT NOW, and AUTH is what sets that: a second
      # sign-on landing between the two frames re-binds this connection, and the
      # read then describes the LATER clinician while this caller adopts it as
      # its own identity. (The lock is also what keeps the two send-then-read
      # pairs from interleaving on the shared socket.)
      # CIANBRPC AUTH, never "BGU AVLOGON" (openrpms#655). Enforced by
      # test/rpms_rpc/forbidden_auth_rpcs_test.rb.
      synchronize_wire do
        # Logged as one call (#1061): the frame and its accept/reject check.
        reply = CallLog.around(self, "CIANBRPC AUTH") do
          auth = exchange("R", pk("UID"), pk(""), pk("0"),
            pk("RPC"), pk(""), pk("CIANBRPC AUTH"),
            *(caller + [ [ "4", avc ] ]).sort_by(&:first).flat_map { |param, value| [ pk(param), pk(""), pk(value) ] })

          # Every failure below fails CLOSED (#245): a rejected or unresolved
          # sign-on must not leave the client attesting an identity — including a
          # PRIOR successful one, since RpmsRpc.client is process-global and
          # reused across sign-ons (client.rb; rpms-rpc#234). So clear session
          # state before raising, not only on the missing-DUZ branch.
          unless printable(auth).match?(/signed on|Good (morning|afternoon|evening)/i)
            clear_signon_state
            raise AuthenticationError, signon_rejection(auth, ac, vc, avc)
          end
          auth
        end
        greeting = printable(reply)

        @authenticated = true
        uid = session_params(reply)[0]
        @session_uid = uid if uid&.match?(/\A\d+\z/) # failure params are "server^volume^UCI^port"
        @current_context = application # ContextScope — AUTH bound it as the AID
        # A broker error on the identity read (parse_cia_reply raises RpcError on
        # the \x01 flag) is a failure to resolve identity. It has to land in the
        # same fail-closed refusal as a missing DUZ - left to propagate it would
        # escape as an RpcError over a half-bound session (@authenticated and
        # @session_uid are already set here).
        duz, name = begin
          signon_identity
        rescue RpcRefusedError
          clear_signon_state
          raise ContextRefusedError, "CIA sign-on: this user may not use #{application}"
        rescue RpcError => e
          clear_signon_state
          raise AuthenticationError,
            RpmsRpc.sanitize_error("CIA sign-on could not read the signed-on user (#{e.message})")
        end

        # The greeting is a display string; the DUZ is the identity everything
        # downstream authorizes against. Gate on a positive DUZ, same as the
        # XUS path (api/authentication.rb duz.positive?).
        unless duz.to_i.positive?
          clear_signon_state
          raise AuthenticationError, RpmsRpc.sanitize_error("CIA sign-on resolved no DUZ")
        end

        @duz = duz
        @signon_user = name
        bind_division(division)
        { success: true, user: @signon_user, duz: @duz.to_i, division: @division[:ien], greeting: greeting.strip }
      end
    end

    # The DUZ and NEW PERSON name of the user this connection just signed on
    # as, [duz, name].
    #
    # Asked with CIAVCXUS VIMINFO, the first identity read VueCentric makes after
    # AUTH (captured from the CIA activity log, bcer-9.0-20260921-134e4f1-ydb,
    # 2026-09-23; cloud-rpms#55). No parameters; the reply is one line,
    # "DUZ^NAME^timeouts^...": the DUZ is piece 1 and the name piece 2, the
    # #200 .01 field (VIMINFO^CIAVCXUS sets it from $P(^VA(200,DUZ,0),U)). It
    # runs in this connection's own broker process, so it can only describe
    # this connection's user.
    #
    # The name comes from here, not from AUTH's greeting (#849). Kernel greets
    # by NICK NAME (#200 field 13) when one is set and by the .01 name only
    # otherwise (XUS1A.m:11, XUSRB5.m:101), so PROVIDER,TEST, whose nickname is
    # TEST, is greeted "Good morning TEST" and a name read from the greeting
    # was nil. Live on bcer-9.0-20261119-f67498c-ydb-demo:
    #   PROV123  greeting "Good morning TEST"        VIMINFO 200^PROVIDER,TEST^...
    #   PMD123   greeting "Good morning PROFILE,MD"  VIMINFO 206^PROFILE,MD^...
    #
    # It is in CIAV VUECENTRIC's RPC multiple, the option sign-on binds
    # (SIGNON_CONTEXT), so it answers for any user. XUS GET USER INFO, which
    # this called before, is in neither CIAV VUECENTRIC nor CIANB MAIN MENU:
    # it worked only for users holding XUPROGMODE, which skips the context
    # check, and was "Access denied" for everyone else. Measured live as
    # PROV123 (no XUPROGMODE) under CIAV VUECENTRIC:
    #   CIAVCXUS VIMINFO   -> 200^PROVIDER,TEST^1800;1800;60^0^0
    #   XUS GET USER INFO  -> Access denied for remote procedure
    #
    # NOT CIANBRPC GETVAR "DUZ", which this used to call and which can never
    # work against a stock CIA broker. RESET^CIANBRPC stores the sign-on
    # environment (DUZ, DUZ0, DUZ2, USER...) in session namespace 0, and
    # GETVAR^CIANBRPC opens with `S:0[$G(NMSP) NMSP="@"` - an empty OR zero
    # namespace is forced to "@", the client-variable namespace. Namespace 0 is
    # unreachable through that RPC by design, so the reply is always "DUZ="
    # with no digits. Verified live on bcer-9.0-20260921-134e4f1-ydb,
    # 2026-09-21, no context bound:
    #   CIANBRPC GETVAR  "DUZ"        -> DUZ=
    #   CIANBRPC GETVAR  "DUZ","0"    -> DUZ=
    #   XUS GET USER INFO             -> 4 / MANAGER,SYSTEM / System Manager / ...
    # while ^XTMP("CIA",uid,"V",0,"DUZ") held 4 the whole time. Once #249 made
    # a missing DUZ fatal, every CIA sign-on failed and so did the openrpms
    # release gate.
    # Framed by #parse_cia_reply, never by hand: splitting on "\x00" and falling
    # back to the whole raw reply leaves the sequence echo as line 1 on a no-data
    # (SNDEOD) reply, and a bare digit echo reads as a positive DUZ - sign-on
    # would attest an identity the broker never resolved. parse_cia_reply
    # consumes the echo unconditionally and returns "" for a reply with no DATA
    # flag, so absence stays absence and #authenticate fails closed on it.

    # AUTH's caller parameters by position, 1 AID, 2 WID and 5 WIP; the
    # credential is 4, and the frame sends them in position order. A blank
    # workstation or address is left out. An address that is not an IP address
    # raises, rather than writing a wrong one into the sign-on log.
    def signon_caller(application, workstation, workstation_ip)
      raise ArgumentError, "application must name an OPTION" if application.to_s.strip.empty?

      params = [ [ "1", application.to_s ] ]
      wid = workstation.to_s.gsub(/[^[:print:]]/, "").strip[0, 40]
      params << [ "2", wid ] unless wid.empty?
      unless workstation_ip.to_s.strip.empty?
        ip = IPAddr.new(workstation_ip.to_s.strip).to_s rescue raise(ArgumentError, "workstation_ip is not an IP address")
        params << [ "5", ip ]
      end
      params
    end

    def signon_identity
      body = CallLog.around(self, "CIAVCXUS VIMINFO") { parse_cia_reply(call_rpc_raw("CIAVCXUS VIMINFO")) }
      duz, name = body.split(/\r\n|\r|\n/).first.to_s.split("^")
      name = name.to_s.strip
      [ duz.to_s[/\A\s*(\d+)\s*\z/, 1], (name unless name.empty?) ]
    end

    # Bind the session's division, DUZ(2), the way VueCentric does (rpms-rpc#293).
    #
    # VueCentric's sign-on calls CIANBRPC DIVGET straight after AUTH (the
    # captured login sequence, cloud-rpms docs/SIMULATE_VUECENTRIC_LOGIN.md),
    # and CIANBRPC DIVSET when the user picks another division. Both are
    # registered on the pinned build (broker_8994.txt) and are CIANB* RPCs,
    # which ACTR^CIANBACT runs under any context.
    #
    # DIVGET^CIANBRPC (CIANBRPC.m:80-89) lists the user's DIVISION multiple
    # (#200 field 16) as "ien^name^station" rows after DATA(0), the division it
    # chose: the one marked default, else the first, else the DUZ(2) Kernel
    # sign-on set. It then calls DIVSET with that choice, so DIVGET is not a
    # pure read: it resets DUZ(2) to the default. DIVSET (:91-95) sets DUZ(2)
    # and saves it in the session, so every later RPC on this connection runs
    # in that division; it accepts ANY number and checks nothing, so the
    # membership check is ours. Live on bcer-9.0 (YDB), 2026-10-20:
    #   SYS123   DIVGET -> "7819" "7819^DEMO IHS CLINIC^8904"
    #   PROV123  DIVGET -> "1" "1^^"
    #
    # With no division named, the session acts in the one DIVGET chose, as
    # VueCentric's does: rpms-rpc follows the chart's login, it does not
    # reshape it. A named division must be one of the user's: DIVSET checks
    # nothing, so sign-on fails closed, and signs the client off, on one the
    # user lacks, and on a user with no division at all. A division whose
    # INSTITUTION has no name is bound as the chart binds it (openrpms#970
    # fixed that in the seeds; a guard here would hide stale data).
    DIVISION_LIST_RPC = "CIANBRPC DIVGET"
    DIVISION_SET_RPC = "CIANBRPC DIVSET"

    # The division this connection acts in, { ien:, name:, station: }, and
    # every division the signed-on user may act in.
    attr_reader :division, :divisions

    def bind_division(requested)
      chosen, *rows = call_rpc(DIVISION_LIST_RPC)
      @divisions = rows.map do |row|
        ien, name, station = row.split("^", -1)
        { ien: ien.to_i, name: name.to_s, station: station.to_s }
      end.select { |d| d[:ien].positive? }.freeze
      target = requested.nil? ? default_division(chosen) : requested_division(requested)

      if target[:ien] != chosen.to_i
        reply = call_rpc(DIVISION_SET_RPC, target[:ien].to_s)
        division_refused("#{DIVISION_SET_RPC} #{target[:ien]} answered #{reply.inspect}") unless reply == [ "1" ]
      end
      @division = target
    rescue RpcError => e
      division_refused("#{e.class.name.split('::').last}: #{e.message}")
    end
    private :bind_division

    # No division named: the one DIVGET chose, as VueCentric takes it, however
    # many the user has. DIVGET falls back to the DUZ(2) Kernel sign-on set,
    # so it answers 0 only when the user has no division at all.
    def default_division(chosen)
      @divisions.find { |d| d[:ien] == chosen.to_i } ||
        division_refused("DUZ #{@duz} has no DIVISION (#{DIVISION_LIST_RPC} chose #{chosen.inspect})")
    end
    private :default_division

    def requested_division(requested)
      ien = requested.to_s[/\A\s*(\d+)\s*\z/, 1].to_i
      @divisions.find { |d| d[:ien] == ien } ||
        division_refused("division #{requested.inspect} is not one of DUZ #{@duz}'s divisions " \
                         "(#{@divisions.map { |d| d[:ien] }.join(', ')})")
    end
    private :requested_division

    def division_refused(why)
      clear_signon_state
      raise AuthenticationError, RpmsRpc.sanitize_error("CIA sign-on bound no division: #{why}")
    end
    private :division_refused

    # Return the client to a fully signed-out state. Clears @duz too: a failed
    # sign-on must not leave a prior user's DUZ readable via #duz.
    def clear_signon_state
      @authenticated = false
      @signon_user = nil
      @session_uid = nil
      @division = nil
      @divisions = nil
      @duz = nil
      @current_context = nil
      @context_bound = false
    end
    private :clear_signon_state

    attr_reader :signon_user, :session_uid

    # Bind a context option.
    #
    # CIA carries the context as a **CTX field on each RPC frame**, not as a
    # separate call: DOACTION^CIANBLIS reads every non-numeric field name into
    # CIA(<NAME>) and names CTX among the known ones (CIANBLIS.m:165,168),
    # ACTR^CIANBACT persists it with SETVAR^CIANBUTL("CTX",…) (:50) and gates
    # every non-CIANB* RPC on it (:55). So a CIA context switch is a
    # client-side state change with NO round trip — and no XWB CREATE CONTEXT
    # (CRCONTXT^XWBSEC), which is itself a non-CIANB* RPC and so would have to
    # be registered to the option currently bound in order to change it.
    #
    # From here on every frame carries CTX. It has to: ACTR persists the CTX
    # it was given (:50) and reads it back from the session when a frame omits
    # one (:49), so a client that stopped sending CTX would silently stay on
    # the last option it named — a "restore" that never happened. Before the
    # first bind no CTX is sent at all, which leaves ACTR to fall back to the
    # sign-on AID (:51) exactly as it does today.
    #
    # Pair with ContextScope#with_context to scope + restore (RpmsRpc::Agg).
    # Synchronized even though it makes no wire call: @current_context drives
    # the CTX field of every subsequent FRAME, so an unlocked bind lands
    # inside another thread's held with_context scope and that thread's next
    # RPC runs under the intruder's option. (Both gate seats found this
    # independently.)
    def create_context(option_name = SIGNON_CONTEXT)
      synchronize_wire do
        raise ConnectionError, "Not connected" unless connected?
        raise AuthenticationError, "Not authenticated" unless authenticated?

        @current_context = option_name
        @context_bound = true # start naming CTX on every frame — see above
        true
      end
    end

    # Call an RPC over the CIA broker and return its reply LINES, the shape
    # XwbClient#call_rpc and BmxClient#call_rpc return: the sequence echo and
    # ack stripped, one printable String per line, and a broker refusal
    # raised as RpcError (#195). Literal string params, plus list params as
    # Hash (named/numeric subscripts) or Array (1-based numeric subscripts) —
    # matching XwbClient's public param convention.
    #
    # It used to return printable(raw): the seq echo and ack became leading
    # text, every line separator became a space and an error flag became
    # data, so a multi-row reply parsed as ONE row whose first piece carried
    # the frame byte (ORWPT LIST ALL "DEMO" -> one patient, DFN wrong).
    #
    # A GLOBAL ARRAY reply (a BMX recordset: BSDX, AGG) is the array's nodes
    # concatenated, each ending in $C(30), the last node a lone $C(31). The
    # CIA broker sends no line break between nodes, so $C(30) is the row
    # boundary and the $C(31) node is the end marker, not a row. Seen live on
    # BSDX HOSPITAL LOCATION (HOSPLOC^BSDX32): the header and every clinic
    # arrived as one line, and Scheduling.hospital_locations returned the
    # header as its only row.
    #
    # The body is split with a limit of -1, so a trailing row break is an
    # empty fragment that can be counted and nothing is dropped unseen.
    # The one-terminator allowance is the body's final row break: that one
    # trailing empty fragment is dropped. When the body has no kept
    # content, a body of exactly one row break is a single empty line
    # terminated once: it returns [] and is not altered. Two or more
    # breaks with nothing else ("\r\r") stay altered. A single final $C(31)
    # fragment is the GLOBAL ARRAY end node, and is dropped without
    # marking the reply altered, only when the body contains no CR or LF.
    # A GLOBAL ARRAY reply is $C(30)-separated nodes with no line break.
    # The one terminator that may follow that end node is dropped too. A
    # body that contains a CR or LF and drops a $C(31) fragment anywhere,
    # including last, is altered. A $C(31) fragment anywhere other than
    # that clean end node, or more than one trailing empty fragment after
    # kept content, is still dropped, and the reply is marked altered.
    # Interior empty lines are kept. A well-formed body returns the same
    # lines as before.
    def call_rpc(rpc_name, *params)
      body = parse_cia_reply(call_rpc_raw(rpc_name, *params))
      lines, altered = cia_reply_lines(body)
      Reply.from_wire(lines, controls: true, altered: altered)
    end

    REPLY_ROW_BREAK = /\r\n|\r|\n|\x1e/
    RECORDSET_END = "\x1f".b
    private_constant :REPLY_ROW_BREAK, :RECORDSET_END

    # Send an RPC and return the raw, unmodified broker response. Client contract:
    # call_rpc_raw must not transform the payload (call_rpc parses it).
    #
    # Param encoding: DOACTION^CIANBLIS reads NAME/SUBSCRIPT/VALUE triples of
    # L()-packed fields; a numeric NAME with an empty SUBSCRIPT sets the
    # scalar P<n>, and repeated triples with a non-empty SUBSCRIPT build the
    # list P<n>(<SUBSCRIPT>) (CIANBLIS.m DOACTION), so string subscripts
    # must cross the wire in M-quoted
    # form ("NAME", embedded quotes doubled) while numeric subscripts stay
    # bare. ACTR^CIANBACT then passes P1..Pn positionally, by reference, to
    # the RPC's tag^routine (DORPC^CIANBACT: CIANBACT.m:66-78).
    def call_rpc_raw(rpc_name, *params)
      raise ConnectionError, "Not connected" unless connected?

      exchange("R") { rpc_frame_fields(rpc_name, params) }
    rescue TimeoutError
      raise_rpc_timeout(rpc_name)
    end

    # Reply lines per the {CIA} reply grammar: #call_rpc already returns
    # them. See #parse_cia_reply for the grammar and why a bare seq echo can
    # never become a field.
    def call_rpc_lines(rpc_name, *params) = call_rpc(rpc_name, *params)

    # Call an RPC whose broker return type is GLOBAL ARRAY (type 4) and read
    # the whole reply to its $C(31) (US) end sentinel — see AGG_ARRAY_END.
    # The reply EMBEDS $C(30) record separators, which were the EOD before #241
    # moved the terminator to \x7f; the default call_rpc/call_rpc_raw read then
    # stopped at the typed header. Use this for the AGG registration RPCs
    # (RpmsRpc::Agg) regardless — it is framed by the $C(31) sentinel. Returns the raw reply
    # (seq echo + \x00 ack + typed header + \x1e-separated records); parse
    # with RpmsRpc::Agg.parse_reply. Same param-encoding contract as
    # call_rpc_raw.
    def call_rpc_global_array(rpc_name, *params)
      global_array_reply(call_rpc_global_array_raw(rpc_name, *params))
    end

    # The frame #call_rpc_global_array reads, unmodified, before it raises a
    # broker error or decodes a byte: the counterpart of #call_rpc_raw.
    # rpc:live's wire trace records both, so a reply the client then raises is
    # recorded like any other (rpms-rpc#957).
    def call_rpc_global_array_raw(rpc_name, *params)
      raise ConnectionError, "Not connected" unless connected?

      exchange("R", terminator: :global_array) { rpc_frame_fields(rpc_name, params) }
    rescue TimeoutError
      raise_rpc_timeout(rpc_name)
    end

    # The reply #call_rpc_global_array returns for the raw frame it read.
    def global_array_reply(raw)
      # A refusal (no such RPC, not in the bound context: CIANBACT error 3, 4, 5) is an error
      # reply ending at EOD, never a $C(31): raise it, as #call_rpc does through parse_cia_reply.
      # This reads the RAW bytes, before any decoding.
      raise_cia_error(raw.byteslice(2..)) if raw.getbyte(1) == 0x01

      # Valid UTF-8 like every other reply (rpms-rpc#463). The framing bytes
      # ($C(0), $C(30), $C(31)) are valid UTF-8 and are kept; only an invalid
      # byte is replaced, and the returned Text says so (Reply.altered?).
      Reply.text(raw)
    end
    private :global_array_reply

    # Client#served_rpcs over CIA reads REMOTE PROCEDURE (#8994) itself: each
    # entry's NAME and INACTIVE, with DDR LISTER, a page at a time. An RPC is
    # served when it has an entry and its INACTIVE is "", 0 or 3, the screen
    # ACTR^CIANBACT applies before it runs one: no entry is error 3, INACTIVE
    # outside "03" is error 5 (CIANBACT.m:46-50), the two refusals that raise
    # RpcNotAvailableError.
    #
    # Not CIANBRPC GETRPCS, though it lists the same entries
    # (CIANBRPC.m:166-171): its #8994 entry is a GLOBAL ARRAY with WORD WRAP
    # ON unset, so OUT^CIANBACT ends each name with a bare `W !`, and the CIA
    # socket has no line terminator on any engine (IRIS opens it "DS" or "S",
    # CIANBLIS TCPOPEN and ZISTCP.m:30-31; YDB with no DELIMITER). The names
    # arrive as one line no client can split (openrpms#957). DDR LISTER is a
    # GLOBAL ARRAY with WORD WRAP ON, so each of its rows ends in CR.
    #
    # DDR LISTER needs an option that lists it: the read binds the sign-on
    # option, CIAV VUECENTRIC, and restores the caller's. A user without that
    # option gets the broker's refusal (RpcRefusedError), not a report.
    REGISTRY_RPC = "DDR LISTER"
    REGISTRY_PAGE = 1000
    SERVED_INACTIVE = [ "", "0", "3" ].freeze

    # The longest NAME #8994 holds: its .01 input transform kills a value
    # over 30 characters (^DD(8994,.01,0)).
    MAX_RPC_NAME = 30

    # It fails closed: an empty registry is a failed read, not a server that
    # serves nothing, and a row that is not IEN^NAME^INACTIVE is a reply this
    # client misread. Either raises rather than report RPCs missing.
    def served_rpcs(names)
      names.to_set & with_context(SIGNON_CONTEXT) { registry_names }
    end

    # Keep the broker session open: the {CIA} poll ACTION ("P", ACTP^CIANBACT,
    # CIANBACT.m:32), the frame VueCentric sends between RPCs. Stock CIANBLIS
    # reads each frame header with a 10 s timeout (DOACTION, $$TCPREAD(8,10));
    # each empty read adds .5 to CIARETRY in concurrent mode (TCPREAD) and the
    # session ends when CIARETRY>5 (QUIT): 11 empty reads, about 110 s
    # (measured on IRIS: closed after 110.2 s, rpms-rpc#707). The YottaDB
    # image's own CIA listener (openrpms ZBROKER) closes sooner, at 60 s, so a
    # host polls well inside 60 s to hold a session on either engine. A host
    # that keeps a signed-in user's session polls at the interval RPMS returns;
    # when the user's own idle limit passes, it stops polling and the broker
    # ends the session.
    #
    # Returns { interval: seconds (the CIANB POLLING INTERVAL parameter, default
    # 60), server_time: Time }. Raises ConnectionError when not connected.
    def poll
      body = parse_cia_reply(exchange("P") { [ pk("UID"), pk(""), pk(@session_uid || "1") ] })
      interval, at = body.to_s.strip.split("^", 2)
      { interval: Integer(interval, exception: false) || 60, server_time: FilemanDateParser.parse_datetime(at) }
    end

    # Synchronized: an unsynchronized teardown can close the socket, or inject
    # its frame, in the middle of another caller's in-flight RPC.
    #
    # End the session the way the broker expects BEFORE dropping the socket.
    # A peer that just vanishes is not noticed at EOF: the single-session
    # listener only gives up on its retry bound, so it sits draining a dead
    # socket while the next connection waits (rpms-rpc#192). Sending the quit
    # action returns the listener to accept at once (#send_quit_action).
    def disconnect
      synchronize_wire do
        send_quit_action if connected?
        reset_connection # closes the socket, clears state, session UID and context
      end
    end

    # Client contract; CIA terminator. Synchronized: this is a PUBLIC read,
    # and an unlocked public read consumes another caller's in-flight reply.
    def read_response = synchronize_wire { read_until_raw(EOD) }

    # The {CIA} reply grammar (#parse_cia_reply says why), as [shape, bytes], raising nothing:
    #   [:data, body]       the \x00 ack, no \x01 in the body, and no M error row (DATA_M_ERROR_ROW,
    #                       DATA_M_ERROR_TABLE)
    #   [:error, text]      the \x01 flag, or a \x01 anywhere after the \x00 ack (a late error, #414);
    #                       text is the CIAERR bytes after it, and any rows before it are dropped.
    #                       Or an M error the read wrote as a row under the \x00 ack; text is that row
    #   [:no_data, ""]      the sequence echo alone (SNDEOD)
    #   [:malformed, rest]  a byte after the echo that is no flag; rest starts at that byte
    # #parse_cia_reply, the conformance case runner (tools/rpc_coverage/case_runner.rb) and rpc:live's
    # wire trace (tools/rpc_coverage/wire_trace.rb) all read replies through it, so they cannot disagree
    # about what a reply is.
    def self.reply_shape(raw)
      rest = raw.to_s.b.byteslice(1..) || "".b # drop the one-byte sequence echo
      case rest.getbyte(0)
      when 0x00 then data_reply_shape(rest.byteslice(1..) || "".b)
      when 0x01 then [ :error, rest.byteslice(1..) || "".b ]
      when nil then [ :no_data, "".b ]
      else [ :malformed, rest ]
      end
    end

    # An M error a read answers AS DATA (Client::M_ERROR_ROW), as a whole row: at the start of the body,
    # or after a $C(30) row break and the line break the broker may write after one (CIANBACT.m:122).
    # Only that row. An engine's error text elsewhere in a reply is data: a report prints the error it
    # hit into its own text ("-%YDB-E-GVUNDEF" in a health summary), and data carries "<...>" ("<UNKNOWN>").
    DATA_M_ERROR_ROW = /(?:\A|\x1e)(?:\r\n|\r|\n)?(#{Regexp.escape(M_ERROR_ROW)}[^\x1e\x1f]*)/

    # A CRS read's M error table (Client::M_ERROR_TABLE): the whole body begins with the header row
    # T00250MError, and its one row "0|..." is the error text. In the FOIA tree only ERR^BGP6GU, ERR^BGP7GU
    # and ERR^BGP8GU write that header; ERR^BGPXGU, their CRS 25 successor, writes the same. Only that table.
    # A row that begins "0" under any other header is data: a CRS queue answers "0^<reason>" for a request it
    # refuses.
    DATA_M_ERROR_TABLE = /\A#{Regexp.escape(M_ERROR_TABLE)}\x1e(?:\r\n|\r|\n)?(0\|[^\x1e\x1f]*)/

    # The shape of a body after the \x00 ack: a late \x01 error first, then an M error row or table, else data.
    def self.data_reply_shape(body)
      err_at = body.index("\x01".b)
      return [ :error, body.byteslice((err_at + 1)..) ] if err_at

      m_error = body[DATA_M_ERROR_ROW, 1] || body[DATA_M_ERROR_TABLE, 1]
      m_error ? [ :error, m_error ] : [ :data, body ]
    end
    private_class_method :data_reply_shape

    private

    # See #call_rpc. The index passed back is the last kept line (or 0
    # when nothing was kept) so Reply.altered? is true when a drop was
    # not the body's final row break, or not a final $C(31) node in a
    # body that contains no CR or LF.
    def cia_reply_lines(body)
      text = body.to_s
      fragments = text.split(REPLY_ROW_BREAK, -1)
      trailing = 0
      trailing += 1 while trailing < fragments.length && fragments[-(trailing + 1)].empty?
      core = trailing.zero? ? fragments : fragments[0...-trailing]
      lines = []
      dropped_end = 0
      core.each do |fragment|
        if fragment.b == RECORDSET_END
          dropped_end += 1
        else
          lines << fragment
        end
      end
      final_end = !core.empty? && core.last.b == RECORDSET_END
      # Every fragment empty means the body kept nothing. The fragment
      # count is the row breaks plus one: ["", ""] is one empty line
      # closed by the final row break, and [] is unaltered. More than
      # one break ("\r\r") stays altered. Kept content still allows only
      # that one trailing empty fragment. A final $C(31) is clean only
      # when the body has no CR or LF.
      no_kept_content = trailing == fragments.length
      extra_break = no_kept_content ? fragments.length > 2 : trailing > 1
      bytes = text.b
      line_break = bytes.include?("\r".b) || bytes.include?("\n".b)
      recordset_end_on_lines = dropped_end.positive? && line_break
      bad_drop = extra_break || dropped_end > 1 || (dropped_end == 1 && !final_end) || recordset_end_on_lines
      altered = bad_drop ? [ lines.empty? ? 0 : lines.length - 1 ] : []
      [ lines, altered ]
    end

    # The served NAMEs in #8994, read with DDR LISTER (LISTC^DDR) by the B
    # index, REGISTRY_PAGE rows a call: "IEN^NAME^INACTIVE" rows, then a
    # "MORE^<last NAME>^" row while there are more. The next page starts FROM
    # that NAME alone: "<NAME>^" would make the caret part of the start value,
    # and a name that only extends it ("BGOCPTPR CLONEOTH" after "BGOCPTPR
    # CLONE") sorts before it and is skipped. NAME is unique (#8994 .01), so
    # resuming by value loses no entry.
    def registry_names
      served = Set.new
      from = nil
      loop do
        params = { "FILE" => "8994", "FIELDS" => "@;.01;.06I", "FLAGS" => "IP", "MAX" => REGISTRY_PAGE.to_s }
        params["FROM"] = from if from
        more = nil
        reply = call_rpc(REGISTRY_RPC, params)
        if reply.any? { |row| [ "[Errors]", "[BEGIN_diERRORS]" ].include?(row) }
          raise RpcError, "#{REGISTRY_RPC} on #8994 answered errors: #{reply.join(' | ')[0, 300]}"
        end

        reply.each do |row|
          next if row.empty? || row.start_with?("[")

          pieces = row.split("^", -1)
          next more = pieces[1] if pieces[0] == "MORE"

          ien, name, inactive = pieces
          unless pieces.size == 3 && ien.match?(/\A\d+\z/) && name.length.between?(1, MAX_RPC_NAME)
            raise ParseError, "#{REGISTRY_RPC} on #8994 answered #{row[0, 60].inspect}, not IEN^NAME^INACTIVE"
          end
          served << name if SERVED_INACTIVE.include?(inactive)
        end
        break if more.nil?
        raise ParseError, "#{REGISTRY_RPC} on #8994 did not advance past #{from.inspect}" if more.empty? || more == from

        from = more
      end
      raise RpcError, "#{REGISTRY_RPC} on #8994 answered no RPC names" if served.empty?

      served
    end

    # CIA length prefix ("L()"): header byte = (num_length_bytes << 4) | (len % 16),
    # then the big-endian length-quotient bytes, then the value. CIA-specific (XWB uses
    # decimal spack/lpack), so it lives here, not in the base.
    def pk(value)
      v = value.to_s.b
      len = v.bytesize
      n = len % 16
      q = len >> 4
      lb = []
      x = q
      while x.positive?
        lb.unshift(x & 0xff)
        x >>= 8
      end
      (((lb.size << 4) | n).chr + lb.map(&:chr).join + v).b
    end

    # Assemble a {CIA} frame, send it, read the reply via the shared base read loop.
    # The header is fixed-width: DOACTION^CIANBLIS reads exactly 8 bytes
    # ("{CIA}" + EOD + 1-byte sequence + action) and echoes the sequence byte
    # back unmodified. The sequence must therefore always be exactly one byte —
    # a counter that reaches 10 would put "1" in the sequence slot and "0" in
    # the action slot, corrupting every frame from the tenth on — so cycle 1..9.
    # Write a frame and read its reply, atomically (Client#wire_operation): the
    # CIA stream carries no correlation id, so an unlocked send-then-read lets a
    # concurrent caller consume this frame's reply — and @seq, which numbers the
    # frames, is shared mutable state besides.
    #
    # Callers whose frame depends on SESSION STATE (@session_uid, the bound
    # context) must pass a BLOCK rather than pre-built fields. Fields evaluated
    # at the call site are assembled before the lock is acquired, so a frame
    # queued behind a sign-on captures the UID and context the sign-on is about
    # to replace, and then sends them anyway.
    def exchange(action, *fields, terminator: EOD, require_connection: true, &build_fields)
      wire_operation(require_connection: require_connection) do
        frame_fields = build_fields ? build_fields.call : fields
        @seq = @seq % 9 + 1
        msg = ("{CIA}" + EOD + @seq.to_s + action + frame_fields.join + EOD).b
        discard_stale_bytes
        send_packet(msg) # base: types a dead-socket write as ConnectionError, clears @connected
        read_reply(terminator)
      end
    end

    # Tell the broker to end this session before the socket is dropped.
    #
    # The {CIA} disconnect is an ACTION frame, not an RPC: DOACTION^CIANBLIS
    # takes the action from header byte 8 (ACT=$E(X,8), CIANBLIS.m:128) and
    # dispatches D @("ACT"_ACT_"^CIANBACT") (CIANBLIS.m:139). Action "D" is
    # ACTD^CIANBACT (CIANBACT.m:24-27): it runs RESET^CIANBRPC() — the session
    # logout and cleanup — then sets CIADATA=1 and CIAQUIT=1. CIAQUIT makes the
    # listener's QUIT() return true (CIANBLIS.m:151-152), so the main loop stops
    # and TCPCLOSE runs (CIANBLIS.m:114-117) instead of the idle retry drain
    # (about 110 s stock, 60 s on the YottaDB listener; #poll).
    #
    # RESET^CIANBRPC quits immediately unless CIA("UID") is set
    # (CIANBRPC.m:102), and DOACTION only populates CIA("UID") from a UID field
    # on the frame, so the quit frame carries the session UID exactly as an RPC
    # frame does — otherwise the broker closes the socket but never releases the
    # session's locks or ^XTMP state.
    #
    # The broker replies to ACTD (CIADATA=1 -> REPLY, CIANBLIS.m:142-143) and
    # then closes, but the close can win the race: a peer-closed read or a
    # broken-pipe write here is the expected outcome of a clean quit, not an
    # error, so swallow it — reset_connection drops our side regardless.
    def send_quit_action
      exchange("D") { [ pk("UID"), pk(""), pk(@session_uid || "1") ] }
    rescue ConnectionError, IOError, SystemCallError
      nil
    end

    # Nothing that reached this client BEFORE a request was written can be that request's reply:
    # the wire lock admits one request at a time, so it is the unread tail of an earlier reply.
    # That tail exists when a reply's body embedded the EOD byte (a global array's $C(30) record
    # separators, or the EOD after its $C(31) sentinel) and the read stopped short. Read as the
    # next call's reply, it put the whole session one call late (rpms-rpc#254, measured
    # 2026-09-23 on BSDX HOSPITAL LOCATION and BMC HEALTH SUMMARY TYPE). Drop it, whether it is
    # already buffered (#read_until_raw keeps bytes past the terminator) or still on the socket.
    def discard_stale_bytes
      @rbuf = "".b
      return unless @socket.respond_to?(:read_nonblock)

      loop { @socket.read_nonblock(65_536) }
    rescue IO::WaitReadable, EOFError
      nil # drained (or the peer closed: the write that follows reports that)
    end

    # Read THIS request's reply, skipping any piece that is not ours.
    #
    # Every CIA reply begins with the request's one-byte sequence echo
    # (CIANBLIS.m:135 `W SEQ`, written UNCONDITIONALLY ahead of REPLY/SNDERR/
    # SNDEOD). That echo is the only correlation this length-free stream carries,
    # so it is how a reply is told from a STALE TAIL of an earlier one that
    # arrived in flight — after discard_stale_bytes drained the socket but before
    # (or during) this read, which is the window #discard_stale_bytes cannot
    # close. A non-empty tail (the remainder of a global-array reply whose body
    # embedded EOD — BSDX/BMC, rpms-rpc#254, measured 2026-09-23) begins with
    # that reply's DATA, not our echo, so it never matches @seq and is skipped;
    # returning it put the whole session one call late (rpms-rpc#289). An empty
    # piece (a late bare EOD, e.g. after a global array's $C(31)) carries no echo
    # and is skipped the same way.
    #
    # A reply we RETURN is this request's by its echo; a well-formed one then
    # carries a valid ack flag — \x00 DATA (CIANBLIS.m:261) or \x01 ERROR (:268)
    # — or none at all (SNDEOD, :273-275, sequence echo only). That ack shape is
    # enforced by #parse_cia_reply, which fails CLOSED (returns "" / raises) on
    # anything else, so an echo-matching but malformed frame is still returned
    # here and refused there rather than silently skipped into a desync.
    #
    # Fail closed on exhaustion: once the retry budget is spent with no piece
    # carrying our echo, raise ConnectionError rather than hand the caller
    # someone else's bytes.
    def read_reply(terminator)
      echo = @seq.to_s.b # the one byte CIANBLIS.m:135 echoes for this frame
      # A small bound: read past stale pieces, but fail closed on a desynced
      # stream rather than loop.
      8.times do
        raw = terminator == :global_array ? read_global_array_raw : read_until_raw(terminator)
        return raw if raw.byteslice(0, 1) == echo
      end
      raise ConnectionError, RpmsRpc.sanitize_error(
        "CIA reply stream out of step: no piece carried sequence echo #{@seq}"
      )
    end

    # One global-array reply, read to the broker's end of data (EOD). A data reply's $C(31) sentinel
    # comes just before that EOD; an error reply (the \x01 flag after the sequence echo) carries no
    # sentinel. Nor does a stock error reply sent as data: ERR^AMHGU writes its "M ERROR|" row over
    # row 1 and returns, so ADML^AMHGDA never writes its closing $C(31) (rpms-rpc#706). Reading on
    # to a sentinel that never comes left each of them waiting out the whole timeout and dropping
    # the session, so the reply is complete at the first EOD.
    #
    # The broker writes nothing between its EOD and the next request, so bytes already received past
    # that EOD can only be more of this reply: a body that embedded the EOD byte (#254, from when the
    # EOD was $C(30)). Only then does the read go on to the sentinel. Bytes not yet received are not
    # waited for: DEL, the EOD since #241, is not in RPMS reply text.
    #
    # An empty first piece is a late EOD from an EARLIER reply that landed in front of this one, after
    # discard_stale_bytes had drained the socket. No reply is empty (each starts with its sequence
    # echo), so it goes back to #read_reply to be skipped. Reading on to the sentinel glued that EOD to
    # the front of this reply: the echo check then refused the whole reply as stale, and the call waited
    # out its timeout while the broker sat waiting for the next request (openrpms#917).
    def read_global_array_raw
      first = read_until_raw(EOD)
      return first if first.empty?
      return first if first.getbyte(1) == 0x01

      if (sentinel = first.index(AGG_ARRAY_END.b))
        return first.byteslice(0, sentinel)
      end
      return first if @rbuf.to_s.empty?

      first + EOD.b + read_until_raw(AGG_ARRAY_END)
    end

    # Build the L()-packed UID/RPC/param fields shared by call_rpc_raw and
    # call_rpc_global_array. Param encoding per DOACTION^CIANBLIS
    # (CIANBLIS.m:128-134): scalar params are NAME/""/VALUE triples; a Hash
    # builds a subscripted list param (string subscripts M-quoted, numerics
    # bare); an Array builds 1-based numeric subscripts.
    def rpc_frame_fields(rpc_name, params)
      parts = [ pk("UID"), pk(""), pk(@session_uid || "1") ]
      # CTX names the context option this RPC is gated against
      # (CIANBLIS.m:165,168 -> CIA("CTX"); CIANBACT.m:50,55). Sent only once a
      # context has actually been bound through create_context — and then on
      # EVERY frame, because ACTR persists the last CTX it saw (:50) and reuses
      # it when a frame omits one (:49). Until then the field is absent and
      # ACTR falls back to the sign-on AID (:51).
      parts.concat([ pk("CTX"), pk(""), pk(@current_context.to_s) ]) if @context_bound
      parts.concat([ pk("RPC"), pk(""), pk(rpc_name) ])
      params.each_with_index do |p, i|
        n = (i + 1).to_s
        case p
        when Hash
          p.each { |k, v| parts.concat([ pk(n), pk(m_subscript(k)), pk(v.to_s) ]) }
        when Array
          p.each_with_index { |v, j| parts.concat([ pk(n), pk((j + 1).to_s), pk(v.to_s) ]) }
        else
          parts.concat([ pk(n), pk(""), pk(p.to_s) ])
        end
      end
      parts
    end

    # The session UID and bound context die with the connection: both are
    # per-broker-session state (AUTH^CIANBRPC allocates the UID;
    # SETVAR^CIANBUTL persists the CTX), so EVERY teardown — including the
    # timeout cleanup wire_operation runs INSIDE the lock — must clear them
    # together with the socket. Overriding here keeps that cleanup under
    # whatever lock the caller already holds. The previous shape re-ran it
    # in a rescue AFTER the lock was released, by which time the socket and
    # session state it reset could already belong to another caller that had
    # reconnected and re-authenticated.
    def reset_connection
      @session_uid = nil
      @signon_user = nil # identity, like the DUZ — a torn-down session names nobody
      @division = nil
      @divisions = nil
      reset_context
      super # base: close socket, clear connection/auth state
    end

    # A CIA reply has no length framing — only the EOD terminator — so a
    # reply abandoned mid-read cannot be resynchronized, and wire_operation
    # has already torn the connection down INSIDE the lock (reset_connection
    # above). By the time this runs the lock is released, so it must not
    # touch client state — it only names the RPC in a typed error, distinct
    # from generic connection loss so callers reconnect + re-authenticate
    # instead of retrying on a corrupted stream.
    def raise_rpc_timeout(rpc_name)
      raise RpcTimeoutError, RpmsRpc.sanitize_error(
        "RPC '#{rpc_name}' timed out after #{@timeout}s; connection closed — reconnect and re-authenticate"
      )
    end

    # List-param subscript in M-literal form for DOACTION's raw splice into
    # P<n>(<SB>) (CIANBLIS.m DOACTION lines 128-134): canonic numerics stay
    # bare; anything else is quoted with embedded quotes doubled. An Array
    # key is a multi-level subscript, each level formed the same way and
    # joined with commas — [1, 0] splices as P<n>(1,0), which is how
    # TIU TEMPLATE GETTEXT wants its text (TIUX(n,0), TIUSRVD.m:82-83).
    # Forget the bound context. The CTX a frame carries is persisted into the
    # SESSION (SETVAR^CIANBUTL, CIANBACT.m:50), so a dead session takes the
    # binding with it — carrying the old value into a new one would name a
    # context this session never bound.
    def reset_context
      @current_context = nil
      @context_bound = false
    end

    # Split a raw {CIA} reply into (flag, body) and return the DATA body, or
    # raise on an error reply. DOACTION^CIANBLIS writes the sequence echo for
    # EVERY reply (`W SEQ`, CIANBLIS.m:136) — UNCONDITIONALLY, before it knows
    # which of three shapes follows — then:
    #
    #   REPLY   `W $C(0),DATA`   the ack byte is \x00 (CIANBLIS.m:261)
    #   SNDERR  `W $C(1)` + CIAERR text (CIANBLIS.m:265,268)
    #   SNDEOD  nothing — sequence echo only, no flag byte (CIANBLIS.m:273)
    #
    # read_until_raw(EOD) stops before the trailing EOD, so the raw reply is
    # `<seq><flag?><body?>`. The old strip only handled `<seq>\x00`, leaving
    # the sequence echo glued to line 0 of the error and no-data shapes — so a
    # rejection minted a DUZ from the sequence byte. Consume the seq echo
    # UNCONDITIONALLY, then branch on the flag:
    #
    #   \x00  -> DATA; return the body, unless it carries \x01 (below)
    #   \x01  -> broker error; raise RpcError with the CIAERR text
    #           (error 3 RpcNotAvailableError, error 4 RpcRefusedError, #363)
    #   none / anything else -> no data or malformed; return "" so the caller
    #           fails closed. A byte that is not a known flag is NEVER treated
    #           as the first field, which is what let the seq echo become a DUZ.
    #
    # An M error can also arrive AFTER the \x00 ack (#414): DATAOUT^CIANBACT
    # writes the ack before OUT streams the rows (CIANBACT.m:105-110), and when
    # OUT fails ETRAP2^CIANBLIS records the error and SNDERR writes \x01 + the
    # CIAERR text into the same reply (CIANBLIS.m:253-269) — right after the
    # ack, or after whatever rows OUT had already written. No data row carries
    # \x01, so the first \x01 anywhere in a DATA body is that error: raise it,
    # and drop any partial rows before it (a half-written read is not a result).
    #
    # And an M error can arrive with no flag at all: a read whose own trap fires
    # writes it as a data row (MERR^AMHGU, Client::M_ERROR_ROW) under the \x00
    # ack, or a CRS read as a table of its own (MERR^BGPXGU, Client::M_ERROR_TABLE).
    # That row raises too (RpcMError), rather than read as a line of data.
    #
    # The split itself is CiaClient.reply_shape, which the case runner reads too.
    def parse_cia_reply(raw)
      shape, bytes = self.class.reply_shape(raw)
      raise_cia_error(bytes) if shape == :error
      shape == :data ? bytes : "".b # SNDEOD (no flag) or malformed — never parse the seq byte as data
    end

    # Raise the typed error for a CIAERR text (the bytes after its \x01 flag), sanitized.
    def raise_cia_error(err_bytes)
      text = RpmsRpc.sanitize_error(printable(err_bytes || "").strip)
      raise Client.rpc_error_for(text), text
    end

    # Longest broker reason a sign-on refusal carries into its message. CHK^CIANBRPC texts are one
    # short sentence (XUS3 / CIANBUTL dialog entries); anything longer is not a reason.
    SIGNON_REASON_MAX = 160

    # The message for a refused CIANBRPC AUTH: the broker's own reason, so a refusal is diagnosable
    # without a packet capture (#175).
    #
    # AUTH^CIANBRPC refuses through CHK^CIANBRPC (CIANBRPC.m:142-144), which sets
    # DATA(0) = RTN_U_text: line 1 of the reply is "code^message". For RTN 4 it then writes the
    # environment (DATA(1)) and the login banner (INTRO^XUS1A into DATA(2)) - neither is a reason,
    # so only line 1 is read. A \x01 reply is a broker error and its text is the reason.
    #
    # The credentials never reach the message: the access code, verify code and encrypted AVC are
    # removed from the reason even if the broker echoed them, before the PHI sanitizer runs.
    def signon_rejection(reply, *secrets)
      rest = reply.to_s.b.byteslice(1..) || "".b # drop the one-byte sequence echo
      rest = rest.byteslice(1..) || "".b if [ 0x00, 0x01 ].include?(rest.getbyte(0)) # DATA / error flag
      line = rest.split(/\r\n|\r|\n/).find { |l| !l.strip.empty? }.to_s
      reason = printable(line).sub(/\A\s*-?\d+\^/, "").squeeze(" ").strip
      secrets.map { |s| printable(s) }.reject { |s| s.strip.empty? }.sort_by { |s| -s.length }.each do |s|
        reason = reason.gsub(Regexp.new(Regexp.escape(s), Regexp::IGNORECASE), "[REDACTED]")
      end
      reason = "#{reason[0, SIGNON_REASON_MAX]}..." if reason.length > SIGNON_REASON_MAX
      RpmsRpc.sanitize_error(reason.empty? ? "CIA sign-on rejected" : "CIA sign-on rejected: #{reason}")
    end

    def m_subscript(key)
      return key.map { |level| m_subscript(level) }.join(",") if key.is_a?(Array)

      s = key.to_s
      s.match?(/\A-?(0|[1-9]\d*)(\.\d+)?\z/) ? s : %("#{s.gsub('"', '""')}")
    end

    def printable(str) = str.to_s.gsub(/[^\x20-\x7e]/, " ")

    # Split a raw {CIA} RPC reply into the "^"-pieces of its params line
    # (line 2; line 1 is the status code prefixed by the sequence echo and
    # ack byte, lines 3+ are message text). Returns [] when absent.
    #
    # Line separator: CRLF, bare CR, or bare LF — the YDB-served broker
    # (rpms-ydb-9.0, verified live 2026-09-03) writes reply lines with bare
    # CR; splitting only on CRLF/LF left the params line unfound, so the
    # broker-assigned session UID was never adopted and every later frame
    # carried the default UID (working only when the broker didn't enforce it).
    def session_params(reply)
      reply.to_s.split(/\r\n|\r|\n/)[1].to_s.split("^")
    end
  end

  CallLog.instrument(CiaClient)
end
