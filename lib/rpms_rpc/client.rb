# frozen_string_literal: true

require "socket"
require "monitor"
# RpmsRpc.sanitize_error and RpmsRpc.configuration live in core.rb. Every raise site below calls
# sanitize_error, so a consumer that requires a client file directly (rpms_rpc/cia_client, as the
# openrpms release gate driver does) must still get it - otherwise any broker error surfaces as
# NoMethodError and the real message is lost. Core, not the entry point: rpms_rpc.rb also
# pulls the mappings and key-capability tables, which a standalone client has no use for.
require "rpms_rpc/core"
require "rpms_rpc/parameter_encoder"
require "rpms_rpc/xml_response_parser"
require "rpms_rpc/xwb_cipher"
require "rpms_rpc/context_scope"
require "rpms_rpc/reply"

module RpmsRpc
  # Abstract base class for RPMS RPC broker clients.
  #
  # Subclass this for protocol-specific clients (RpmsRpc::XwbClient,
  # RpmsRpc::CiaClient, RpmsRpc::BmxClient). Provides connection lifecycle, authentication,
  # cipher encryption, and response parsing helpers. Each subclass
  # implements its own wire protocol.
  #
  # Subclass contract (must define):
  #   connect(host, port)         — open socket and perform protocol handshake
  #   disconnect                  — send shutdown command and close socket
  #   call_rpc(name, *params)     — encode, send, read, and parse one RPC call
  #   call_rpc_raw(name, *params) — send RPC, return raw string response
  #   read_response               — read and decode one protocol response
  class Client
    # current_context / with_context — RPC registration is OPTION-scoped, so
    # an API whose RPCs live under their own option scopes itself to it.
    include ContextScope

    # Error classes
    class ConnectionError < Error; end
    class AuthenticationError < Error; end
    # Raised when RPMS credentials are missing or set to the dev-only
    # PROV123/PROV123!! defaults outside a development environment.
    # Subclass of AuthenticationError so existing rescue blocks keep
    # working, but callers can distinguish "credential misconfigured"
    # from "credential rejected by broker".
    class CredentialError < AuthenticationError; end
    # RPMS accepted the codes, but the user may not use the context sign-on
    # binds, so a host can say that instead of asking for their codes again
    # (#501). Subclass of AuthenticationError: sign-on still fails closed.
    class ContextRefusedError < AuthenticationError; end
    class RpcError < Error; end
    # A request cannot be put on the wire within the protocol's framing limits,
    # so nothing was sent and the connection is untouched (#472). XWB and BMX
    # each have a subclass that names its limit. It is an RpmsRpc::Error so a
    # caller that rescues the gem's errors sees it.
    #
    # The rule for the API (#480): a method whose own contract is a failure
    # hash rescues it and answers with that hash, giving the reason in the
    # hash's own reason key and naming the limit, never the value. A write
    # that makes several calls also says what the calls before the refused one
    # filed, and ProgressNote.update_text names the note it was given (ien:),
    # so a host that created the note first can retract it. A method whose
    # contract is to raise documents what it raises: the behavioral-health
    # writers raise their SaveError saying nothing was sent, and code that
    # calls call_rpc directly gets this error. README "Request size limits"
    # lists the methods.
    class FrameTooLongError < Error; end
    # Broker errors, kept distinct so a host can tell them apart (#363), in the
    # spirit of HTTP status classes:
    #   RpcNotAvailableError  the server does not serve this RPC: no #8994 entry
    #                         on the build, or marked inactive (404/501-like)
    #   RpcRefusedError       the RPC is served, but not to this user in the bound
    #                         context option (403-like)
    #   RpcMError             an M error: the routine ran and failed, or the broker
    #                         failed writing its reply (500-like, #357)
    #   RpcError              any other broker error
    #   ConnectionError       the connection was lost (502/503-like)
    #   RpcTimeoutError       the reply did not come in time (504-like)
    # Every transport (CIA, XWB, BMX) raises the same class for the same case.
    # An API method never answers empty in place of any of them.
    class RpcNotAvailableError < RpcError; end
    class RpcRefusedError < RpcError; end
    # XWB CREATE CONTEXT refused the option over XWB or BMX: the user does not
    # hold it, or the server has no such option (#756). `option` names it and
    # the message carries the server's reason. A subclass of RpcRefusedError,
    # so it reads like CIA's refusal of the same user, which arrives as
    # RpcRefusedError at the first RPC the option registers (the CIA bind sends
    # nothing). Not ContextRefusedError, the CIA sign-on's AuthenticationError.
    class ContextBindRefusedError < RpcRefusedError
      attr_reader :option

      def initialize(message = nil, option: nil)
        super(message)
        @option = option
      end
    end
    class RpcMError < RpcError; end
    class TimeoutError < ConnectionError; end
    # Raised when a single RPC's reply times out mid-call. Subclass of
    # TimeoutError (and so ConnectionError) so existing rescue blocks keep
    # working, but distinct so callers can tell "this one RPC hung" from a
    # dead broker. The client closes the socket first — a reply abandoned
    # mid-read cannot be resynchronized — so callers may reconnect and
    # re-authenticate rather than retrying on a corrupted stream.
    class RpcTimeoutError < TimeoutError; end
    # Raised when a reply arrived but cannot be read in the shape the call
    # promises (e.g. a registry row that is not IEN^NAME^INACTIVE). The data
    # is not returned: a misread reply is never data.
    class ParseError < Error; end

    # How each broker words "this RPC is not served" (#363):
    #   CIA      3 Unknown remote procedure: NAME                     no #8994 entry (CIANBACT)
    #   XWB/BMX  Remote Procedure 'NAME' doesn't exist on the server. (XWBPRS.m:130, BMXMBRK.m:72)
    #   XWB/BMX  Remote Procedure 'NAME' cannot be run at this time.  INACTIVE (same lines)
    NOT_AVAILABLE_PATTERN = /
      Unknown\ remote\ procedure
      | Remote\ Procedure\ '.*'\ (?:doesn't\ exist|cannot\ be\ run|not\ found)
    /xi

    # How each broker words "served, but not to this session" (#363):
    #   CIA      4 Access denied for remote procedure: NAME   $$CANRUN^CIANBACT false (CIANBACT.m:49)
    #   XWB      The remote procedure NAME is not registered to the option OPT.  (XQCS.m:75)
    #   XWB/BMX  Application context has not been created!    (XWBSEC.m:26, BMXMSEC.m:27)
    #   XWB/BMX  User NAME does not have access to option OPT. $$CHK^XQCS: BMX direct
    #            mode checks every RPC against BMXRPC for the user (rpms-rpc#792)
    REFUSED_PATTERN = /
      Access\ denied\ for\ remote\ procedure
      | remote\ procedure\ .*\ is\ not\ registered\ to\ the\ option
      | Application\ context\ has\ not\ been\ created
      | does\ not\ have\ access\ to\ option
    /xi

    # How each broker words "the M code failed" (#357):
    #   CIA      1 The server has reported the following error: <$ZS>
    #            error 1: ETRAP2^CIANBLIS calls ERRCHK^CIANBACT(1,1,ECSAV) (CIANBLIS.m:253-256),
    #            the text is dialog 199412001 (GETDLG^CIANBUTL, CIANBUTL.m:175-181)
    #   XWB      M  ERROR=<$ZS>   the Kernel %ZTER frame (two spaces)
    #   BMX      M ERROR=<$ZS>    BMXMON ETRAP (one space, rpms-rpc#282)
    #   CRS      0|MUMPS error: "<$ZE>"   the row of the M error table a CRS read answers as data (M_ERROR_TABLE)
    M_ERROR_PATTERN = /
      \A1\s+The\ server\ has\ reported\ the\ following\ error
      | \A\x18?M\ {1,2}ERROR
      | \A0\|MUMPS\ error:
    /x

    # And how a read words it AS DATA, with no broker error at all: MERR^AMHGU, the M error trap of every
    # AMHG (Behavioral Health) read, writes the row "M ERROR|MUMPS error: ""<$ZE>""" over row 1 of its
    # BMX-ADO table and returns (AMHGU.m:108-120). It matches M_ERROR_PATTERN, so it raises RpcMError.
    M_ERROR_ROW = "M ERROR|"

    # And how a CRS (Clinical Reporting, BGP) read words it: MERR^BGPXGU, the M error trap of the CRS 25 reads,
    # has ERR^BGPXGU replace the whole reply with a one-column BMX-ADO table, this header row and then the row
    # "0|MUMPS error: ""<$ZE>""" (BGPXGU is not in the FOIA tree; BGP8GU.m:86-100 is the same trap in an
    # earlier CRS). That row matches M_ERROR_PATTERN, so it raises RpcMError.
    M_ERROR_TABLE = "T00250MError"

    # The error class a broker error message raises: RpcNotAvailableError,
    # RpcRefusedError, RpcMError, or RpcError for anything else.
    def self.rpc_error_for(message)
      text = message.to_s
      return RpcNotAvailableError if text.match?(NOT_AVAILABLE_PATTERN)
      return RpcRefusedError if text.match?(REFUSED_PATTERN)
      return RpcMError if text.match?(M_ERROR_PATTERN)

      RpcError
    end

    # Shared constants
    EOT = "\x04"        # frame terminator for XWB ([XWB]1130) and BMX ({BMX})
    # Frame terminator for CIA ({CIA}, CIANBLIS). The client DECLARES it as
    # header byte 6 and the broker adopts it (CIA("EOD")=$A(X,6), CIANBLIS.m:128);
    # TCPREADL then ends the field list the instant a field's L() length-prefix
    # HEADER byte equals it (`Q:X=CIA("EOD")`, CIANBLIS.m:233). That header is
    # `(quotient_byte_count << 4) | (len % 16)`, so its high nibble is the number
    # of length bytes the value needs (0-2 under 1 MB, <=4 under 4 GB). The
    # terminator MUST therefore have a high nibble no field header can reach:
    # \x7f (DEL, high nibble 7) would require a >= 2**52-byte value — impossible —
    # so no L()-packed field can ever collide with it. The old \x1e (high nibble
    # 1) collided with every value whose length was 14 mod 16 in 16..4095 bytes
    # (a 30-byte list value packs header \x1e), truncating the frame mid-field
    # and dropping the session on the second DDR FILER (rpms-rpc#241). DEL also
    # never appears in RPMS ASCII reply text, so reply framing is unaffected —
    # and the type-4 GLOBAL ARRAY reply's internal \x1e (RS) separators no longer
    # collide with the terminator either.
    EOD = "\x7f"
    RECV_SIZE = 4096
    DEFAULT_TIMEOUT = 30 # seconds

    # Traditional VistA/Kernel cipher table (from XUSRB1.m) — lives in
    # RpmsRpc::XwbCipher so non-Client code (e.g. the ESignature API) can
    # encrypt too; kept aliased here for backward compatibility.
    CIPHER_TABLE = XwbCipher::TABLE

    attr_reader :host, :port, :connected, :timeout

    def initialize(host: nil, port: nil, timeout: nil)
      @host = host || ENV.fetch("VISTA_RPC_HOST", "localhost")
      @port = (port || ENV.fetch("VISTA_RPC_PORT", default_port.to_s)).to_i
      @timeout = (timeout || ENV.fetch("VISTA_RPC_TIMEOUT", DEFAULT_TIMEOUT.to_s)).to_i
      @socket = nil
      @connected = false
      @authenticated = false
      @duz = nil
      @rbuf = "".b # bytes received past the last reply's terminator; see #read_until_raw
      @wire_lock = Monitor.new
    end

    # Serializes the send-then-read pair on this client's socket.
    #
    # The broker speaks a bare request/response stream with NO per-message
    # correlation id: whoever reads next gets whatever the socket has. Two
    # threads sharing one client therefore swap replies — and since
    # `RpmsRpc.client` is process-global, "two threads" is "two clinicians
    # signing on at once", each minted from the other's DUZ, role and
    # security keys.
    #
    # Reentrant (Monitor), so a multi-RPC sequence can hold the lock across
    # its own nested calls.
    #
    # RESIDUAL LIMIT — this makes a request/response pair atomic. It does NOT
    # give each user their own broker session: one process-global client holds
    # ONE authenticated RPMS identity, so a later sign-on still re-binds the
    # shared session away from an earlier one. Per-session or pooled clients
    # are the real fix — see rpms-rpc#234.
    def synchronize_wire(&block)
      @wire_lock.synchronize(&block)
    end

    # Run one send-then-read pair as an atomic wire operation.
    #
    # A lock around the write and the read is not enough on its own. THREE
    # more things have to happen inside it, each of which leaked across
    # callers when it did not:
    #
    #   * The connection re-check. Passing `connected?` before blocking on the
    #     monitor proves nothing — the caller ahead may have timed out and torn
    #     the socket down while this one waited.
    #   * Building the frame. A frame assembled from @session_uid or the bound
    #     context BEFORE the lock carries state a sign-on has since replaced,
    #     and gets sent anyway. Pass a builder block, not built fields.
    #   * Timeout cleanup. A read that times out leaves the reply IN FLIGHT and
    #     the stream desynchronized; the next caller would read it as its own.
    #     The socket is closed before the lock is released, so there is no
    #     window in which anyone can pick it up.
    def wire_operation(require_connection: true)
      synchronize_wire do
        raise ConnectionError, "Not connected" if require_connection && !connected?

        begin
          yield
        rescue TimeoutError
          # Desynchronized: the peer may still answer. Nobody may reuse this
          # socket, so it does not survive the lock.
          reset_connection
          raise
        rescue ConnectionError
          # Already typed by a lower layer — but the teardown still happens
          # HERE, inside the lock, so the socket cannot be left half-dead
          # (or torn down later by an unlocked recovery path).
          reset_connection
          raise
        rescue SystemCallError, IOError => e
          # A mid-read EPIPE/ECONNRESET, or a write from a client that does not
          # go through #send_packet, must not propagate raw and leave
          # @connected lying: type it, and tear the connection down under the lock.
          reset_connection
          raise ConnectionError,
                "Connection lost mid-operation: #{RpmsRpc.sanitize_error(e.message)}"
        end
      end
    end

    # -- subclass contract ----------------------------------------------------

    def connect(_host, _port)
      raise NotImplementedError, "#{self.class} must implement #connect"
    end

    def disconnect
      raise NotImplementedError, "#{self.class} must implement #disconnect"
    end

    def call_rpc(_name, *_params)
      raise NotImplementedError, "#{self.class} must implement #call_rpc"
    end

    def call_rpc_raw(_name, *_params)
      raise NotImplementedError, "#{self.class} must implement #call_rpc_raw"
    end

    def read_response
      raise NotImplementedError, "#{self.class} must implement #read_response"
    end

    # Reply LINES, per this transport's reply grammar.
    #
    # Line-positional consumers (DataMapper#line_field mappings) read
    # through this: a transport whose call_rpc returned a String would be
    # indexed CHARACTER by character — a reply beginning with sequence echo
    # "2" + ACK parses as DUZ 2, error 0, success: a plausible WRONG
    # identity. Every live client's call_rpc returns lines (CIA since #195);
    # the String branch is for stand-ins that return one.
    def call_rpc_lines(rpc_name, *params)
      reply = call_rpc(rpc_name, *params)
      return reply if reply.is_a?(Reply)

      # Split a BINARY copy: a String tagged UTF-8 that holds an invalid byte
      # cannot be split at all. Every line then leaves through Reply, so a
      # plain Array from a stand-in client is valid UTF-8 too and says so if
      # it had to be altered (rpms-rpc#463).
      return Reply.from_wire(reply) if reply.is_a?(Array)

      lines = split_response(reply.to_s.b)
      # A Text that altered something: the flag survives the split, on the
      # lines holding the replacement character or, when the alteration left
      # no trace (control characters), on every line.
      Reply.from_wire(lines, altered: Reply.altered_indexes(reply, lines))
    end

    # -- connection state -----------------------------------------------------

    # True only when the handshake completed AND the socket is still open.
    # Both the @connected flag (set after handshake / cleared on error) and
    # the live socket state must agree, so error/timeout paths can't leave
    # the object reporting connected with a half-dead socket.
    def connected?
      return false unless @connected
      return false unless @socket
      return false if @socket.closed?
      true
    end

    def hostname
      @host
    end

    def authenticated?
      @authenticated
    end

    def set_authenticated(duz)
      @authenticated = true
      @duz = duz
    end

    # Forget the signed-on identity: a new sign-on is re-binding the broker
    # session, so until it succeeds the client is nobody's.
    def clear_authenticated
      @authenticated = false
      @duz = nil
    end

    def duz
      @duz
    end

    # -- compatibility (#366) -------------------------------------------------

    # Which RPCs this release of the gem sends that the server does not serve:
    # an RpmsRpc::Compatibility::Report, grouped by API module. Run it once,
    # after sign-on. It reports by default; strict: true raises
    # Compatibility::MissingRpcsError when anything is missing, for a host that
    # wants to fail at boot. See RpmsRpc::Compatibility. Required here, not at
    # the top: a standalone client require stays as small as it was
    # (standalone_require_test.rb).
    def compatibility(strict: false)
      require "rpms_rpc/compatibility"
      Compatibility.check(self, strict: strict)
    end

    # The subset of `names` the server serves, as a Set, asked without running
    # any of them. Each broker client answers with the RPC its broker offers
    # for the question (CiaClient, XwbClient); a client without one raises.
    def served_rpcs(_names)
      raise Error, "#{self.class.name} cannot ask its server which RPCs it serves; " \
                   "the compatibility check runs over CIA (CiaClient) or XWB (XwbClient)"
    end

    # -- VistA signon ---------------------------------------------------------

    # Run XUS SIGNON SETUP (returns environment data array)
    def signon_setup
      raise ConnectionError, "Not connected" unless connected?

      call_rpc("XUS SIGNON SETUP")
    end

    # Authenticate with VistA using Access/Verify codes.
    # Returns { success: true, duz: } hash or raises AuthenticationError.
    # The division (DUZ(2)) is then bound the way a stock XWB client does
    # (#450): see #bind_division. Pass division: (an INSTITUTION #4 IEN the
    # user may sign on to) to choose one of the user's divisions.
    def authenticate(access_code = nil, verify_code = nil, division: nil, **)
      raise ConnectionError, "Not connected" unless connected?

      ac, vc = resolve_credentials(access_code, verify_code)

      # SETUP and AV CODE are one indivisible sequence: they establish the
      # broker session identity every later RPC on this client rides. A
      # concurrent sign-on landing between them re-binds that identity.
      # SETUP, AV CODE **and the commit of the resulting identity** are one
      # indivisible sequence. Committing @duz after releasing the lock let a
      # sign-on that had already been superseded write its DUZ over the live
      # one: the client believed it was 301 while the broker session was 302.
      synchronize_wire do
        signon_setup # Step 1: XUS SIGNON SETUP

        # Step 2: XUS AV CODE with encrypted credentials.
        # Never "BGU AVLOGON" (openrpms#655). Enforced by
        # test/rpms_rpc/forbidden_auth_rpcs_test.rb.
        # Logged with the client's verdict on the reply (#1061).
        duz_str = CallLog.around(self, "XUS AV CODE") do
          reply = call_rpc_raw("XUS AV CODE", xwb_encrypt("#{ac};#{vc}"))

          lines = reply.split("\r\n")
          lines = reply.split("\n") if lines.length <= 1
          duz = lines[0]&.strip || "0"

          if duz == "0" || duz.empty?
            err_msg = lines[3]&.strip if lines.length > 3
            raise AuthenticationError, RpmsRpc.sanitize_error(
              err_msg.nil? || err_msg.empty? ? "Authentication failed" : err_msg
            )
          end
          duz
        end

        @authenticated = true
        @duz = duz_str
        bind_division(division)
        { success: true, duz: duz_str.to_i, division: @division[:ien] }
      end
    end

    # Bind the session's division, DUZ(2), the way the stock XWB client (the
    # Delphi RPC Broker, and BMX's .NET one) does (rpms-rpc#450, the XWB/BMX
    # twin of CiaClient#bind_division).
    #
    # XUS DIVISION GET is DIVGET^XUSRB2 on the pinned build (bcer-9.0; the
    # XUSRB5 twin is not the registered one). It answers RET(0) = the number
    # of divisions the user must choose from, then "ien^name^station^default"
    # per division. For a user with one division it sets DUZ(2) to it itself
    # and answers 0 with no rows (an IRIS stack, 2026-10-21: MANAGER,SYSTEM,
    # one division, answered "0" and DUZ(2)=7819), so the bound division is
    # read back with XUS GET USER INFO; for more it lists them and leaves
    # DUZ(2) as sign-on left it, which is when the stock client shows its
    # picker and calls XUS DIVISION SET. DIVSET^XUSRB2 looks the value up in
    # the user's own DIVISION multiple (#200 field 16, FIND1^DIC) and answers
    # 1 only when it set DUZ(2): the membership check is the server's, unlike
    # CIA's DIVSET. Both RPCs are in XUS SIGNON, so they need no context.
    #
    # No division named: one division binds as DIVGET set it; more than one
    # binds the one flagged default, and with none flagged the sign-on fails
    # closed rather than guess (the stock client would ask the user). A named
    # division must be one of the user's, and DIVSET must answer 1.
    DIVISION_LIST_RPC = "XUS DIVISION GET"
    DIVISION_SET_RPC = "XUS DIVISION SET"
    USER_INFO_RPC = "XUS GET USER INFO"
    USER_INFO_DIVISION_LINE = 3

    # The division this connection acts in, { ien:, name:, station:, default: },
    # and every division the signed-on user may act in.
    attr_reader :division, :divisions

    def bind_division(requested)
      count, *rows = call_rpc_lines(DIVISION_LIST_RPC)
      @divisions = rows.first(count.to_i).map { |row| parse_division(row) }.select { |d| d[:ien].positive? }.freeze

      if @divisions.empty?
        # DIVGET answered 0: the server bound the user's one division (or the
        # site's) itself. A named division still goes through DIVSET, which
        # refuses one the user lacks; then the bound one is read back.
        set_division(requested) if requested
        @division = bound_division
        @divisions = [ @division ].freeze
      else
        target = requested.nil? ? default_division : requested_division(requested)
        set_division(target[:ien]) if requested || @divisions.size > 1
        @division = target
      end
    rescue RpcRefusedError => e
      # The codes were accepted, but the broker refuses the user its first RPC:
      # over BMX, a user without the BMXRPC option (BMX checks every RPC
      # against it, ADDCTXT^BMXMSEC). Sign-on fails closed and says so, as
      # CiaClient does for CIAV VUECENTRIC (#501, rpms-rpc#792).
      broker_refused(e.message)
    rescue RpcError => e
      division_refused("#{e.class.name.split('::').last}: #{e.message}")
    end
    private :bind_division

    def parse_division(row)
      ien, name, station, default = row.to_s.split("^", -1)
      { ien: ien.to_i, name: name.to_s, station: station.to_s, default: default.to_i == 1 }
    end
    private :parse_division

    # DIVSET^XUSRB2 resolves its argument with FIND1^DIC on the user's DIVISION
    # multiple ("MX": the pointed-to INSTITUTION by name or station number), so
    # a bare IEN answers 0 (an IRIS stack, 2026-10-21: "7819" -> 0, "8904" -> 1,
    # "`7819" -> 1). The backtick form names the IEN exactly, as FileMan reads it.
    def set_division(ien)
      reply = call_rpc_lines(DIVISION_SET_RPC, "`#{ien}")
      division_refused("#{DIVISION_SET_RPC} #{ien} answered #{reply.inspect}") unless reply.first.to_s.strip == "1"
    end
    private :set_division

    # The division the server holds for this session: XUS GET USER INFO's
    # fourth line, DUZ(2)^station name^station number (USERINFO^XUSRB2).
    def bound_division
      line = call_rpc_lines(USER_INFO_RPC)[USER_INFO_DIVISION_LINE].to_s
      d = parse_division(line)
      division_refused("DUZ #{@duz} has no division bound (#{USER_INFO_RPC} line #{USER_INFO_DIVISION_LINE + 1}: #{line.inspect})") unless d[:ien].positive?
      d.merge(default: true)
    end
    private :bound_division

    def default_division
      return @divisions.first if @divisions.size == 1

      @divisions.find { |d| d[:default] } ||
        division_refused("DUZ #{@duz} has #{@divisions.size} divisions and none is the default: name one with division:")
    end
    private :default_division

    def requested_division(requested)
      ien = requested.to_s[/\A\s*(\d+)\s*\z/, 1].to_i
      @divisions.find { |d| d[:ien] == ien } ||
        division_refused("division #{requested.inspect} is not one of DUZ #{@duz}'s divisions " \
                         "(#{@divisions.map { |d| d[:ien] }.join(', ')})")
    end
    private :requested_division

    # A refused division leaves the client signed off: a session with the
    # wrong DUZ(2) is worse than none.
    def division_refused(why)
      forget_signon
      raise AuthenticationError, RpmsRpc.sanitize_error("#{self.class.name.split('::').last} sign-on bound no division: #{why}")
    end
    private :division_refused

    # The broker refused the signed-on user its first RPC (rpms-rpc#792).
    def broker_refused(why)
      forget_signon
      raise ContextRefusedError, RpmsRpc.sanitize_error("#{self.class.name.split('::').last} sign-on: this user may not use the broker (#{why})")
    end
    private :broker_refused

    def forget_signon
      @authenticated = false
      @duz = nil
      @division = nil
      @divisions = nil
      @current_context = nil
    end
    private :forget_signon

    # Set application context (required before calling most RPCs).
    #
    # Bind and commit are ONE unit under the wire lock. Committing
    # @current_context after the lock released let a bind that had already
    # been superseded overwrite the live one: client state and the broker's
    # bound option then disagreed, and a later with_context for the stale
    # name saw a match and SKIPPED the rebind — RPCs ran under the other
    # thread's option. Same defect class as committing @duz after the lock.
    #
    # Once "Not connected" and "Not authenticated" have passed, the old name
    # is dropped (@current_context = nil) before the CREATE CONTEXT frame is
    # sent, and option_name is stored only after the reply is "1". Any
    # exception after that point — RpcError from a refusal, a timeout, an
    # interrupt — leaves it nil, still under this lock. There is no rescue:
    # clearing only StandardError kept the old name when the frame had
    # already gone out. CRCONTXT^XWBSEC kills XQY0 and XQY before it answers,
    # so the session has no context; keeping the old name would make a later
    # with_context for that name skip the rebind. current_context equals the
    # previous name after a failed bind only when nothing was sent.
    # ContextScope#with_context then re-binds the caller's previous context
    # (scope entry or nested). If that restore is refused too,
    # current_context stays nil. XwbClient and BmxClient use this method.
    # CiaClient binds on the client and does not share this path.
    #
    # A refusal raises ContextBindRefusedError naming the option (#756).
    # CRCONTXT^XWBSEC puts its reason in both RESULT and XWBSEC (XWBSEC.m), so
    # it can arrive two ways: as the reply (BMX, seen live: "User ... does not
    # have access to option AGGRPC", "The context '...' does not exist on
    # server."), or as XWB's security packet, which XwbClient#read_response
    # raises as an RpcError. An M error or an unserved RPC is not a refusal of
    # the option and propagates as it is.
    def create_context(option_name = "OR CPRS GUI CHART")
      synchronize_wire do
        raise ConnectionError, "Not connected" unless connected?
        raise AuthenticationError, "Not authenticated" unless authenticated?

        encrypted = xwb_encrypt(option_name)
        # Unknown until the reply is "1". The frame is about to be sent, so
        # any exception from here on must not leave the previous name.
        @current_context = nil
        CallLog.around(self, "XWB CREATE CONTEXT") do # logged with the client's verdict (#1061)
          begin
            reply = call_rpc_raw("XWB CREATE CONTEXT", encrypted)
          rescue RpcMError, RpcNotAvailableError
            raise
          rescue RpcError => e
            context_bind_refused(option_name, e.message)
          end
          context_bind_refused(option_name, reply) unless reply&.strip == "1"
        end

        @current_context = option_name # ContextScope — lets APIs scope + restore
        true
      end
    end

    def context_bind_refused(option_name, reason)
      raise ContextBindRefusedError.new(
        RpmsRpc.sanitize_error("Failed to create context '#{option_name}': #{reason.to_s.strip}"),
        option: option_name
      )
    end
    private :context_bind_refused

    # -- credential resolution ------------------------------------------------

    DEV_DEFAULT_ACCESS = "PROV123"
    DEV_DEFAULT_VERIFY = "PROV123!!"
    private_constant :DEV_DEFAULT_ACCESS, :DEV_DEFAULT_VERIFY

    # Resolve the access / verify pair from (in order) explicit args,
    # then ENV. In a non-development environment, refuses to fall through
    # to the DEV_DEFAULT_* values — raises CredentialError so a
    # misconfigured deploy can't silently talk to the broker as a debug
    # account.
    #
    # Development detection: `Rails.env == "development"` if Rails is
    # loaded; otherwise `ENV["VISTA_RPC_ENV"] == "development"`. Anything
    # unset is treated as production for strict-by-default safety.
    def resolve_credentials(access_code, verify_code)
      ac = access_code || ENV["RPMS_ACCESS_CODE"]
      vc = verify_code || ENV["RPMS_VERIFY_CODE"]

      if development_environment?
        ac ||= DEV_DEFAULT_ACCESS
        vc ||= DEV_DEFAULT_VERIFY
        return [ ac, vc ]
      end

      # Blank strings (empty / whitespace-only) are just as broken as
      # unset credentials. Don't let an empty ENV value bypass the check.
      if blank_credential?(ac) || blank_credential?(vc)
        raise CredentialError,
              "RPMS credentials not configured. Set RPMS_ACCESS_CODE and " \
              "RPMS_VERIFY_CODE in the environment (or pass explicit args " \
              "to #authenticate) — production deploys must not rely on " \
              "the development PROV123 fallback."
      end

      # Reject if EITHER value equals its dev default — a half-copied
      # config (one real value, one PROV123 placeholder) is just as
      # broken as the all-defaults case.
      if ac == DEV_DEFAULT_ACCESS || vc == DEV_DEFAULT_VERIFY
        raise CredentialError,
              "RPMS credentials include the development PROV123 / " \
              "PROV123!! default value. Refusing to authenticate against " \
              "a production broker with any debug credential."
      end

      [ ac, vc ]
    end

    def development_environment?
      if defined?(Rails) && Rails.respond_to?(:env) && Rails.env
        Rails.env.development?
      else
        ENV["VISTA_RPC_ENV"] == "development"
      end
    end
    private :development_environment?

    def blank_credential?(value)
      value.nil? || value.to_s.strip.empty?
    end
    private :blank_credential?

    # XWB cipher encryption (matches $$ENCRYP^XUSRB1 in M)
    def xwb_encrypt(plaintext)
      XwbCipher.encrypt(plaintext)
    end

    # -- encoding / parsing helpers -------------------------------------------

    # Encode a single parameter using ParameterEncoder
    def encode_param(param)
      ParameterEncoder.encode(param)
    end
    alias_method :encode_parameter, :encode_param

    # Parse RPC response using XmlResponseParser when XML, else pass through
    def parse_rpc_response(response)
      return [] if response.nil? || response.empty? || (response.is_a?(String) && response.strip.empty?)

      if response.is_a?(String) && response.strip.start_with?("<")
        begin
          XmlResponseParser.parse(response)
        rescue XmlResponseParser::ParseError => e
          raise RpcError, "Failed to parse RPC response: #{e.message}"
        rescue XmlResponseParser::RpcError => e
          raise RpcError, e.message
        end
      else
        response
      end
    end

    # Read until EOT marker (compatibility alias).
    # Synchronized: an unlocked public read consumes whatever reply is in
    # flight on the socket — another caller's.
    def read_until_eot
      synchronize_wire { read_response }
    end

    # Get local IP address
    def local_ip
      Socket.ip_address_list.find { |ai| ai.ipv4? && !ai.ipv4_loopback? }&.ip_address || "127.0.0.1"
    end

    private

    # Default port — overridden by subclasses
    def default_port
      9100
    end

    # Close socket and reset state
    def reset_connection
      @socket&.close
      @socket = nil
      @rbuf = "".b # unread bytes belong to the dead socket
      @connected = false
      @authenticated = false
      @duz = nil
    end

    # Open a TCP socket to the broker
    def open_socket(host, port)
      @host = host
      @port = port
      @socket = connect_tcp(host, port)
      @socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
    rescue Errno::ECONNREFUSED, Errno::ETIMEDOUT, Errno::EHOSTUNREACH, Socket::ResolutionError => e
      @connected = false
      raise ConnectionError, "Failed to connect to #{host}:#{port} - #{e.message}"
    end

    # The TCP connection itself, apart so a test can inject a failure by
    # overriding it in a subclass (no stubbing of TCPSocket).
    def connect_tcp(host, port)
      TCPSocket.new(host, port)
    end

    # Send raw bytes to the broker
    def send_packet(packet)
      @socket.write(packet)
      @socket.flush
    rescue IOError => e
      @connected = false
      raise ConnectionError, "Connection lost - stream closed: #{e.message}"
    rescue Errno::ECONNRESET
      @connected = false
      raise ConnectionError, "Connection lost - reset by server"
    rescue Errno::EPIPE
      @connected = false
      raise ConnectionError, "Connection lost - broken pipe"
    rescue Errno::ENOTCONN
      @connected = false
      raise ConnectionError, "Connection lost - socket not connected"
    rescue SocketError => e
      @connected = false
      raise ConnectionError, "Connection lost - network error: #{e.message}"
    end

    # Back-compat alias for the XWB/BMX path (terminator EOT).
    def read_until_eot_raw = read_until_raw(EOT)

    # Read from socket until `terminator`, with timeout via IO.select. Terminator is
    # protocol-specific: XWB/BMX use EOT (\x04), CIA uses EOD (\x7f). Shared by all clients.
    # Read up to (not including) the next `terminator`, and KEEP whatever arrived after it.
    #
    # A recv returns whatever the kernel has, which can run past the terminator: two replies in
    # one segment, or a reply whose body EMBEDS the terminator (a CIA global-array reply carries
    # $C(30) record separators, which WERE the CIA EOD until #241 moved it to \x7f — the surplus
    # handling below is kept because a reply can still run past the terminator in one recv). This used to keep the bytes before
    # the terminator and silently discard the rest of the chunk. That lost data rows when they
    # arrived in the same segment, and left them on the socket when they arrived in a later one,
    # where the NEXT call read them as its own reply and every reply after that belonged to the
    # call before it (rpms-rpc#254, measured 2026-09-23). The surplus now waits in @rbuf for the
    # next read, and the transport decides what it is (CiaClient checks each reply's sequence
    # echo and skips a stale tail).
    def read_until_raw(terminator = EOT)
      return "" unless @socket

      term = terminator.b
      buf = @rbuf || "".b
      @rbuf = "".b
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @timeout
      # Resume each scan just behind the previous end of the buffer rather
      # than from byte 0: a global-array reply arrives over many recvs, and
      # rescanning the whole accumulation every time is quadratic in the
      # reply size. The overlap keeps a terminator that straddles two chunks
      # findable.
      scan_from = 0
      loop do
        if (idx = buf.index(term, scan_from))
          @rbuf = buf.byteslice((idx + term.bytesize)..) || "".b
          return buf.byteslice(0, idx)
        end
        scan_from = [ buf.bytesize - term.bytesize + 1, 0 ].max

        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        if remaining <= 0
          @connected = false
          raise TimeoutError, "RPC read timed out after #{@timeout}s"
        end

        if @socket.is_a?(BasicSocket) || @socket.is_a?(IO)
          begin
            unless IO.select([ @socket ], nil, nil, remaining)
              @connected = false
              raise TimeoutError, "RPC read timed out after #{@timeout}s"
            end
          rescue TypeError
            # StringIO or other non-selectable IO in tests — skip select
          end
        end

        chunk = @socket.recv(RECV_SIZE)
        if chunk.nil? || chunk.empty?
          @connected = false
          raise ConnectionError, "Connection closed by server"
        end
        buf << chunk.b
      end
    rescue IO::TimeoutError => e
      # A timeout, not generic connection loss: it must reach the timeout
      # teardown in wire_operation, or the desynchronized socket stays open
      # and the next caller reads the abandoned reply as its own.
      @connected = false
      raise TimeoutError, "RPC read timed out: #{e.message}"
    rescue IOError => e
      @connected = false
      raise ConnectionError, "Connection lost - stream closed: #{e.message}"
    rescue Errno::ECONNRESET
      @connected = false
      raise ConnectionError, "Connection lost - reset by server"
    rescue Errno::EPIPE
      @connected = false
      raise ConnectionError, "Connection lost - broken pipe"
    rescue Errno::ENOTCONN
      @connected = false
      raise ConnectionError, "Connection lost - socket not connected"
    rescue SocketError => e
      @connected = false
      raise ConnectionError, "Connection lost - network error: #{e.message}"
    end

    # Check for M errors returned as data (not via SNDERR).
    #
    # Some Brokers prefix error payloads with \x18 (CAN, wire-level error
    # sentinel) before the "M  ERROR=" frame. String#strip does not remove
    # \x18, so anchor-matching on the raw response misses these — peel the
    # sentinel before the regex.
    def check_for_rpc_error(response)
      return if response.nil? || response.empty?

      clean = response.sub(/\A\x18/, "").strip.gsub(/\x00+$/, "")
      # "M  ERROR" is the XWB/Kernel %ZTER frame (two spaces); BMXMON's ETRAP
      # writes "M ERROR=" with ONE space (BMXMON.m ETRAP/CONNERR) and it arrives
      # as DATA (sec/app packet lengths both 0), so allow one OR two spaces or
      # the error would read as a successful reply (rpms-rpc#282).
      if clean.match?(/\A(?:M {1,2}ERROR|E?Remote Procedure '.*' doesn't exist|E?Remote Procedure '.*' not found)/i)
        raise Client.rpc_error_for(clean), clean
      end
    end

    # Split response string into lines (gateway convention).
    #
    # One trailing terminator (CRLF, or the LF/CR that String#chomp("\n")
    # removes) is the end of the reply and is dropped. A second trailing
    # terminator is left in place and the reply is marked altered, the same
    # way CiaClient marks a drop that is not the single final row break
    # (Reply.altered? via an altered line index). A string with no
    # terminator, including an empty string, is unchanged.
    def split_response(response)
      text = response.dup
      drop_one_terminator!(text)
      lines = split_response_lines(text)
      return lines unless trailing_terminator?(text)

      Reply.from_wire(lines, altered: [ lines.empty? ? 0 : lines.length - 1 ])
    end

    def drop_one_terminator!(text)
      return unless trailing_terminator?(text)

      if text.end_with?("\r\n")
        text.delete_suffix!("\r\n")
      else
        text.chomp!("\n")
      end
    end

    def trailing_terminator?(text)
      text.end_with?("\n") || text.end_with?("\r")
    end

    def split_response_lines(text)
      if text.include?("\r\n")
        text.split("\r\n", -1)
      elsif text.include?("\n")
        text.split("\n", -1)
      else
        text.empty? ? [] : [ text ]
      end
    end
  end

  # One log entry per outermost broker RPC call (rpms-rpc#1061), written
  # through RpmsRpc.logger when the host sets one, and nothing at all when it
  # does not. An entry carries the RPC name, the bound context, the duration
  # and the outcome (the exception CLASS on failure): never a parameter, a
  # reply or an exception message, which can hold PHI or credentials.
  module CallLog
    WIRE_METHODS = %i[call_rpc call_rpc_raw call_rpc_lines call_rpc_global_array call_rpc_global_array_raw].freeze
    ACTIVE_KEY = :rpms_rpc_call_log_active
    UNSAFE = /[^\x20-\x7e]|"/n

    # Prepend a wrapper for each wire method `klass` defines, and only those,
    # so respond_to? is unchanged.
    def self.instrument(klass)
      wrapper = Module.new
      WIRE_METHODS.each do |name|
        next unless klass.method_defined?(name)

        wrapper.define_method(name) do |rpc_name, *params, &block|
          CallLog.around(self, rpc_name) { super(rpc_name, *params, &block) }
        end
      end
      klass.prepend(wrapper)
    end

    # Run the call, logging it once per outermost call on `client` (a
    # fiber-local set of the clients with a call in flight). The context and
    # the clock are read once the wire lock is held, so the entry names the
    # context the call ran under and the lock wait is not call time; the entry
    # is written after this wrapper releases the lock.
    def self.around(client, rpc_name)
      logger = RpmsRpc.logger
      return yield if logger.nil?

      active = (Thread.current[ACTIVE_KEY] ||= {}.compare_by_identity)
      return yield if active.key?(client)

      # Async exceptions (Timeout, Thread#raise) reach only the call itself;
      # one arriving during the bookkeeping or the write is delivered after it.
      outcome = nil
      Thread.handle_interrupt(Object => :never) do
        active[client] = true
        begin
          Thread.handle_interrupt(Object => :immediate) do
            locked(client) do
              context = client.respond_to?(:current_context) ? client.current_context : nil
              started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
              begin
                result = yield
                outcome = [ :info, context, elapsed(started), nil ]
                result
              rescue Exception => e # rubocop:disable Lint/RescueException -- logged, then re-raised unchanged
                outcome = [ :warn, context, elapsed(started), e.class ]
                raise
              end
            end
          end
        ensure
          active.delete(client)
          write(logger, rpc_name, *outcome) if outcome
        end
      end
    end

    def self.locked(client, &block)
      client.respond_to?(:synchronize_wire) ? client.synchronize_wire(&block) : block.call
    end

    def self.elapsed(started) = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000.0

    # Builds and writes the entry. Nothing here may change the call: a logger
    # (or a value) that fails is swallowed.
    def self.write(logger, rpc_name, level, context, ms, error_class)
      outcome = "ok"
      if error_class
        named = error_class.ancestors.find { |a| a.is_a?(Class) && a.name }
        outcome = "error error=#{clean(named&.name)}"
      end
      logger.public_send(level, %(rpms_rpc.call rpc="#{clean(rpc_name)}" context="#{context.nil? ? 'none' : clean(context)}" ) +
        %(duration_ms=#{format('%.1f', ms)} outcome=#{outcome}))
    rescue Exception # rubocop:disable Lint/RescueException -- only the logger's own raises reach here
      nil
    end

    def self.clean(value) = value.to_s.b.gsub(UNSAFE, "?").force_encoding(Encoding::UTF_8)
  end
end
