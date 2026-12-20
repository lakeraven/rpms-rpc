# frozen_string_literal: true

require "minitest/autorun"
require "logger"
require "stringio"
require "rpms_rpc/core"
require "rpms_rpc/cia_client"
require "rpms_rpc/xwb_client"
require "rpms_rpc/bmx_client"

# rpms-rpc#1061: each RPC call a broker client makes is logged once, through
# RpmsRpc.logger, with its name, bound context, duration and outcome, and never
# a parameter, a reply or an error message. Real client classes over fake
# sockets: the instrumentation under test is the shipped one.
module RpcCallLogHelpers
  EOD = RpmsRpc::Client::EOD

  # Synthetic sentinels. None may ever appear in a log entry.
  ACCESS = "SYNTHAC99"
  VERIFY = "SYNTHVC99!!"
  SIGNATURE = "SIGSYNTH42"
  DFN = "987654321"
  REPLY = "SECRETREPLYTEXT"
  ERR_REPLY = "ERRREPLYSECRET"
  SENTINELS = [ ACCESS, VERIFY, SIGNATURE, DFN, REPLY, ERR_REPLY ].freeze

  # A logger double that records [level, message].
  class Capture
    attr_reader :entries

    def initialize = @entries = []
    def info(message) = @entries << [ :info, message ]
    def warn(message) = @entries << [ :warn, message ]
    def messages = @entries.map(&:last)
  end

  # A logger whose every method raises.
  class BrokenLogger
    def info(_message) = raise("logger down")
    def warn(_message) = raise("logger down")
  end

  # A socket answering one canned reply per write. `reply` is a String, or a
  # block receiving the bytes just written (the CIA reply echoes the frame's
  # sequence digit). `raise_on_read` makes the read fail instead.
  class Socket
    attr_reader :writes

    def initialize(reply = nil, raise_on_read: nil, &block)
      @reply = block || ->(_) { reply }
      @raise = raise_on_read
      @writes = []
      @pending = "".b
    end

    def write(str)
      @writes << str.b
      @pending << @reply.call(str.b).to_s.b unless @raise
      str.bytesize
    end

    def recv(_n)
      raise @raise if @raise

      chunk = @pending.dup
      @pending = "".b
      chunk
    end

    def flush; end
    def close = @closed = true
    def closed? = !!@closed
    def setsockopt(*); end
  end

  def log_entries = @log.messages

  def install_logger(logger = Capture.new)
    @log = logger
    RpmsRpc.logger = logger
    logger
  end

  # [name, builder, ok_reply, error replies...] per client: `wire` is the raw
  # bytes a socket answers, `context` is bound as current_context.
  def build(kind, reply: nil, raise_on_read: nil, context: "OR CPRS GUI CHART", connected: true)
    case kind
    when :cia
      c = RpmsRpc::CiaClient.new
      sock = Socket.new(raise_on_read: raise_on_read) { |w| w.byteslice(6, 1) + reply.to_s }
      c.instance_variable_set(:@seq, 0)
    when :xwb
      c = RpmsRpc::XwbClient.new
      sock = Socket.new(reply, raise_on_read: raise_on_read)
    when :bmx
      c = RpmsRpc::BmxClient.new
      sock = Socket.new(reply, raise_on_read: raise_on_read)
    end
    c.instance_variable_set(:@socket, sock)
    c.instance_variable_set(:@connected, connected)
    c.instance_variable_set(:@timeout, 1)
    c.instance_variable_set(:@current_context, context)
    c
  end

  # The bytes a successful reply carries on each wire.
  def ok_reply(kind, text = REPLY)
    case kind
    when :cia then "\x00#{text}#{EOD}"
    when :xwb, :bmx then "\x00\x00#{text}\x04"
    end
  end

  # An application-error reply (RpcError) carrying ERR_REPLY in its message.
  def error_reply(kind)
    case kind
    when :cia then "\x01#{ERR_REPLY}#{EOD}"
    when :xwb, :bmx then "\x00#{ERR_REPLY.bytesize.chr}#{ERR_REPLY}\x04"
    end
  end

  # A refusal in the security packet (XWB/BMX): RpcRefusedError.
  def refused_reply(kind)
    text = "The remote procedure ZZ #{ERR_REPLY} is not registered to the option OR CPRS GUI CHART."
    "#{text.bytesize.chr}#{text}\x00\x04"
  end

  def parse(entry)
    {
      rpc: entry[/\brpc="([^"]*)"/, 1],
      context: entry[/\bcontext="([^"]*)"/, 1],
      duration: entry[/\bduration_ms=(\S+)/, 1],
      outcome: entry[/\boutcome=(\S+)/, 1],
      error: entry[/\berror=(\S+)/, 1]
    }
  end

  def assert_entry(entry, rpc:, context: "OR CPRS GUI CHART", outcome: "ok", error: nil)
    ctx = context == :any ? '[^"]+' : Regexp.escape(context)
    assert_match(/\Arpms_rpc\.call rpc="#{Regexp.escape(rpc)}" context="#{ctx}" duration_ms=\S+ outcome=#{outcome}/, entry)
    fields = parse(entry)
    assert_equal rpc, fields[:rpc]
    assert_equal context, fields[:context] unless context == :any
    assert Float(fields[:duration]) >= 0, "duration_ms must parse as a number >= 0: #{entry.inspect}"
    assert_equal outcome, fields[:outcome]
    error.nil? ? assert_nil(fields[:error]) : assert_equal(error, fields[:error])
    refute_includes entry, "\n", "an entry is one line"
  end

  def refute_leaks(entries, extra = [])
    entries.each do |entry|
      (SENTINELS + extra).each { |s| refute_includes entry, s, "log entry leaked #{s.inspect}: #{entry.inspect}" }
    end
  end
end

class RpcCallLogConfigTest < Minitest::Test
  def teardown = RpmsRpc.reset!

  def test_logger_defaults_to_nil_after_requiring_core_alone
    RpmsRpc.reset!
    assert_respond_to RpmsRpc, :logger
    assert_nil RpmsRpc.logger
  end

  def test_logger_writer_sets_it
    logger = Object.new
    RpmsRpc.logger = logger
    assert_same logger, RpmsRpc.logger
  end

  def test_configure_block_sets_the_same_value
    logger = Object.new
    RpmsRpc.configure { |c| c.logger = logger }
    assert_same logger, RpmsRpc.logger
    assert_same logger, RpmsRpc.configuration.logger
  end

  def test_reset_clears_it
    RpmsRpc.logger = Object.new
    RpmsRpc.reset!
    assert_nil RpmsRpc.logger
  end

  def test_core_alone_defines_it_without_loading_a_client
    out = IO.popen([ RbConfig.ruby, "-Ilib", "-e", 'require "rpms_rpc/core"; p RpmsRpc.logger; p RpmsRpc.respond_to?(:logger=)' ], err: [ :child, :out ], &:read)
    assert_equal "nil\ntrue\n", out
  end

  def test_an_xwb_client_still_has_no_global_array_call
    refute RpmsRpc::XwbClient.new(host: "127.0.0.1", port: 9100).respond_to?(:call_rpc_global_array)
  end
end

class RpcCallLogTest < Minitest::Test
  include RpcCallLogHelpers

  def setup = RpmsRpc.reset!
  def teardown = RpmsRpc.reset!

  CLIENTS = %i[cia xwb bmx].freeze

  # -- scenario: each call is logged once ------------------------------------

  CLIENTS.each do |kind|
    %i[call_rpc call_rpc_raw call_rpc_lines].each do |wire|
      define_method("test_#{kind}_#{wire}_logs_exactly_one_ok_entry") do
        install_logger
        c = build(kind, reply: ok_reply(kind))
        result = c.public_send(wire, "ORWPT ID INFO", DFN)
        refute_nil result
        assert_equal 1, log_entries.size, "expected one entry, got #{log_entries.inspect}"
        assert_entry log_entries.first, rpc: "ORWPT ID INFO"
        assert_equal :info, @log.entries.first.first
      end
    end
  end

  def test_cia_global_array_calls_log_exactly_one_entry_each
    %i[call_rpc_global_array call_rpc_global_array_raw].each do |wire|
      install_logger
      c = build(:cia, reply: "\x00#{REPLY}\x1e\x1f#{EOD}")
      c.public_send(wire, "AGG LIST", "x")
      assert_equal 1, log_entries.size, "#{wire}: #{log_entries.inspect}"
      assert_entry log_entries.first, rpc: "AGG LIST"
      refute_leaks log_entries
    end
  end

  def test_the_return_value_is_unchanged_by_logging
    CLIENTS.each do |kind|
      RpmsRpc.reset!
      bare = build(kind, reply: ok_reply(kind)).call_rpc_raw("ORWPT ID INFO", DFN)
      install_logger
      logged = build(kind, reply: ok_reply(kind)).call_rpc_raw("ORWPT ID INFO", DFN)
      assert_equal bare, logged, kind.to_s
    end
  end

  def test_the_bound_context_is_logged
    install_logger
    build(:xwb, reply: ok_reply(:xwb), context: "OR CPRS GUI CHART").call_rpc("ORWPT ID INFO", DFN)
    build(:xwb, reply: ok_reply(:xwb), context: "XUS SIGNON").call_rpc("ORWPT ID INFO", DFN)
    assert_entry log_entries[0], rpc: "ORWPT ID INFO", context: "OR CPRS GUI CHART"
    assert_entry log_entries[1], rpc: "ORWPT ID INFO", context: "XUS SIGNON"
  end

  def test_no_context_logs_none
    CLIENTS.each do |kind|
      install_logger
      build(kind, reply: ok_reply(kind), context: nil).call_rpc("XUS SIGNON SETUP")
      assert_entry log_entries.last, rpc: "XUS SIGNON SETUP", context: "none"
    end
  end

  def test_a_stdlib_logger_works_and_writes_one_line
    io = StringIO.new
    RpmsRpc.logger = Logger.new(io)
    build(:xwb, reply: ok_reply(:xwb)).call_rpc("ORWPT ID INFO", DFN)
    lines = io.string.lines
    assert_equal 1, lines.size
    assert_match(/rpms_rpc\.call rpc="ORWPT ID INFO" context="OR CPRS GUI CHART" duration_ms=\S+ outcome=ok/, lines.first)
    refute_leaks lines
  end

  def test_duration_covers_the_wire_time
    install_logger
    c = build(:xwb, reply: ok_reply(:xwb))
    sock = c.instance_variable_get(:@socket)
    sock.define_singleton_method(:recv) { |n| sleep 0.05; super(n) }
    c.call_rpc("ORWPT ID INFO", DFN)
    assert_operator Float(parse(log_entries.first)[:duration]), :>=, 40.0
  end

  def test_two_calls_log_two_entries
    install_logger
    c = build(:bmx, reply: ok_reply(:bmx))
    c.call_rpc("ORWPT ID INFO", DFN)
    c.call_rpc("ORWPT SELECT", DFN)
    assert_equal [ "ORWPT ID INFO", "ORWPT SELECT" ], log_entries.map { |e| parse(e)[:rpc] }
  end

  def test_a_nested_call_on_one_thread_counts_once_as_the_outermost
    install_logger
    c = build(:xwb, reply: ok_reply(:xwb))
    # A wire method that calls another wire method on the same thread.
    c.define_singleton_method(:call_rpc_lines) { |name, *p| call_rpc(name, *p) }
    c.call_rpc_lines("ORWPT ID INFO", DFN)
    assert_equal 1, log_entries.size
    assert_entry log_entries.first, rpc: "ORWPT ID INFO"
  end

  # -- scenario: a failed call logs the error class, never the reply ----------

  CLIENTS.each do |kind|
    %i[call_rpc call_rpc_raw].each do |wire|
      define_method("test_#{kind}_#{wire}_rpc_error_logs_class_at_warn_and_reraises") do
        install_logger
        c = build(kind, reply: error_reply(kind))
        if kind == :cia && wire == :call_rpc_raw
          # CIA's call_rpc_raw returns the error frame unparsed: no raise, so an ok entry at info.
          refute_nil c.call_rpc_raw("ORWPT ID INFO", DFN)
          assert_equal 1, log_entries.size, log_entries.inspect
          assert_equal :info, @log.entries.first.first
          assert_entry log_entries.first, rpc: "ORWPT ID INFO"
        else
          error = assert_raises(RpmsRpc::Client::RpcError) { c.public_send(wire, "ORWPT ID INFO", DFN) }
          assert_equal 1, log_entries.size, log_entries.inspect
          assert_equal :warn, @log.entries.first.first
          assert_entry log_entries.first, rpc: "ORWPT ID INFO", outcome: "error", error: error.class.name
        end
        refute_leaks log_entries
      end
    end
  end

  def test_a_refusal_logs_its_subclass_name_never_the_message
    %i[xwb bmx].each do |kind|
      install_logger
      c = build(kind, reply: refused_reply(kind))
      error = assert_raises(RpmsRpc::Client::RpcRefusedError) { c.call_rpc("ORWPT ID INFO", DFN) }
      assert_includes error.message, ERR_REPLY # the exception keeps its message; the log must not
      assert_entry log_entries.last, rpc: "ORWPT ID INFO", outcome: "error", error: "RpmsRpc::Client::RpcRefusedError"
      refute_leaks [ log_entries.last ]
    end
  end

  def test_not_connected_logs_the_connection_error_and_reraises_it
    CLIENTS.each do |kind|
      install_logger
      c = build(kind, reply: ok_reply(kind), connected: false)
      error = assert_raises(RpmsRpc::Client::ConnectionError) { c.call_rpc("ORWPT ID INFO", DFN) }
      assert_equal "Not connected", error.message
      assert_equal 1, log_entries.size, "#{kind}: #{log_entries.inspect}"
      assert_entry log_entries.first, rpc: "ORWPT ID INFO", outcome: "error", error: "RpmsRpc::Client::ConnectionError"
    end
  end

  def test_a_socket_failure_logs_a_transport_error_and_reraises
    CLIENTS.each do |kind|
      install_logger
      c = build(kind, raise_on_read: Errno::ECONNRESET)
      error = assert_raises(RpmsRpc::Client::ConnectionError) { c.call_rpc("ORWPT ID INFO", DFN) }
      assert_equal 1, log_entries.size, "#{kind}: #{log_entries.inspect}"
      assert_entry log_entries.first, rpc: "ORWPT ID INFO", context: :any, outcome: "error", error: error.class.name
      assert_equal :warn, @log.entries.first.first
    end
  end

  def test_an_rpc_timeout_logs_its_class
    install_logger
    c = build(:xwb, raise_on_read: RpmsRpc::Client::RpcTimeoutError)
    error = assert_raises(RpmsRpc::Client::TimeoutError) { c.call_rpc("ORWPT ID INFO", DFN) }
    assert_equal 1, log_entries.size, log_entries.inspect
    assert_entry log_entries.first, rpc: "ORWPT ID INFO", context: :any, outcome: "error", error: error.class.name
  end

  # -- scenario: parameters never reach the log, on every client -------------

  SECRET_CALLS = [
    [ "XUS AV CODE", [ "#{ACCESS};#{VERIFY}" ] ],
    [ "XUS AV CODE", [ ACCESS, VERIFY ] ],
    [ "ORWU VALIDSIG", [ SIGNATURE ] ],
    [ "ORWPT ID INFO", [ DFN ] ],
    [ "ORWPT SELECT", [ DFN, SIGNATURE ] ]
  ].freeze

  CLIENTS.each do |kind|
    define_method("test_#{kind}_no_parameter_or_reply_reaches_the_log_on_success") do
      install_logger
      SECRET_CALLS.each do |rpc, params|
        c = build(kind, reply: ok_reply(kind))
        c.call_rpc(rpc, *params)
        c.call_rpc_raw(rpc, *params)
        c.call_rpc_lines(rpc, *params)
      end
      assert_equal SECRET_CALLS.size * 3, log_entries.size
      refute_leaks log_entries
      assert(log_entries.all? { |e| e.include?("outcome=ok") })
    end

    define_method("test_#{kind}_no_parameter_or_error_text_reaches_the_log_on_an_rpc_error") do
      install_logger
      SECRET_CALLS.each do |rpc, params|
        c = build(kind, reply: error_reply(kind))
        assert_raises(RpmsRpc::Client::RpcError) { c.call_rpc(rpc, *params) }
      end
      assert_equal SECRET_CALLS.size, log_entries.size
      refute_leaks log_entries
      assert(log_entries.all? { |e| e.include?("outcome=error") && e.include?("error=RpmsRpc::Client::RpcError") })
    end

    define_method("test_#{kind}_no_parameter_reaches_the_log_on_a_transport_error") do
      install_logger
      SECRET_CALLS.each do |rpc, params|
        assert_raises(RpmsRpc::Client::ConnectionError) { build(kind, reply: "", connected: false).call_rpc(rpc, *params) }
        assert_raises(RpmsRpc::Client::ConnectionError) { build(kind, raise_on_read: Errno::ECONNRESET).call_rpc(rpc, *params) }
      end
      assert_equal SECRET_CALLS.size * 2, log_entries.size
      refute_leaks log_entries
    end
  end

  # A patient read through a public API module, on a real CiaClient over a
  # fake socket: the DFN, and what the broker answered, stay out of the log.
  def test_a_patient_read_through_the_api_module_logs_no_dfn_and_no_reply_text
    require "rpms_rpc"
    install_logger
    c = build(:cia, reply: "\x00#{DFN}^#{REPLY},SYNTH^#{REPLY}#{EOD}")
    RpmsRpc.with_client(c) { RpmsRpc::Patient.find(DFN) }
    refute_empty log_entries, "a patient read is RPC calls, each logged"
    log_entries.each { |e| assert_match(/\Arpms_rpc\.call rpc="[^"]+" context="[^"]+" duration_ms=\S+ outcome=\w+/, e) }
    refute_leaks log_entries
  end

  # -- scenario: no logger, no output ----------------------------------------

  def test_without_a_logger_nothing_is_written_to_stdout_or_stderr
    CLIENTS.each do |kind|
      assert_nil RpmsRpc.logger
      assert_output("", "") do
        build(kind, reply: ok_reply(kind)).call_rpc("ORWPT ID INFO", DFN)
        build(kind, reply: ok_reply(kind)).call_rpc_raw("ORWPT ID INFO", DFN)
        assert_raises(RpmsRpc::Client::RpcError) { build(kind, reply: error_reply(kind)).call_rpc("ORWPT ID INFO", DFN) }
        assert_raises(RpmsRpc::Client::ConnectionError) { build(kind, connected: false).call_rpc("ORWPT ID INFO", DFN) }
      end
    end
  end

  def test_without_a_logger_results_and_errors_match_a_logged_run
    CLIENTS.each do |kind|
      RpmsRpc.reset!
      bare = build(kind, reply: ok_reply(kind)).call_rpc("ORWPT ID INFO", DFN)
      bare_error = assert_raises(RpmsRpc::Client::RpcError) { build(kind, reply: error_reply(kind)).call_rpc("X", DFN) }
      install_logger
      logged = build(kind, reply: ok_reply(kind)).call_rpc("ORWPT ID INFO", DFN)
      logged_error = assert_raises(RpmsRpc::Client::RpcError) { build(kind, reply: error_reply(kind)).call_rpc("X", DFN) }
      assert_equal bare.to_a, logged.to_a
      assert_equal bare_error.class, logged_error.class
      assert_equal bare_error.message, logged_error.message
    end
  end

  # -- a logger that raises never changes the call ----------------------------

  def test_a_raising_logger_does_not_change_a_successful_call
    CLIENTS.each do |kind|
      RpmsRpc.reset!
      expected = build(kind, reply: ok_reply(kind)).call_rpc("ORWPT ID INFO", DFN).to_a
      RpmsRpc.logger = BrokenLogger.new
      got = build(kind, reply: ok_reply(kind)).call_rpc("ORWPT ID INFO", DFN)
      assert_equal expected, got.to_a, kind.to_s
    end
  end

  def test_a_raising_logger_does_not_replace_the_rpcs_own_exception
    CLIENTS.each do |kind|
      RpmsRpc.logger = BrokenLogger.new
      error = assert_raises(RpmsRpc::Client::RpcError) { build(kind, reply: error_reply(kind)).call_rpc("ORWPT ID INFO", DFN) }
      refute_equal "logger down", error.message
      error = assert_raises(RpmsRpc::Client::ConnectionError) { build(kind, connected: false).call_rpc("ORWPT ID INFO", DFN) }
      assert_equal "Not connected", error.message
    end
  end
end
