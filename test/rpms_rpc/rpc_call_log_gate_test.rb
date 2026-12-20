# frozen_string_literal: true

require_relative "rpc_call_log_test"
require "timeout"

# rpms-rpc#1061, gate round 1: gaps the first spec left open.
class RpcCallLogGateTest < Minitest::Test
  include RpcCallLogHelpers

  def setup = RpmsRpc.reset!
  def teardown = RpmsRpc.reset!

  AUTH_OK = "0\r\n7^DEMO.EXAMPLE.ORG^DEMO CLINIC\r\n\r\nGood evening USER,DEMO\r\n"
  AUTH_BAD = "0\r\n7^DEMO.EXAMPLE.ORG^DEMO CLINIC\r\n\r\nSign-on rejected\r\n"
  VIMINFO = "63^USER,DEMO^1800;1800;60^0^0"
  DIVGET = "7819\r7819^DEMO IHS CLINIC^8904\r"

  # A real CiaClient over a socket that answers each frame by the RPC it names.
  def cia_signon_client(auth_reply: AUTH_OK, raise_on_read: nil)
    c = RpmsRpc::CiaClient.new
    sock = Socket.new(raise_on_read: raise_on_read) do |w|
      seq = w.byteslice(6, 1)
      body = if w.include?("CIANBRPC AUTH") then auth_reply
      elsif w.include?("CIAVCXUS VIMINFO") then VIMINFO
      elsif w.include?("CIANBRPC DIVGET") then DIVGET
      else "ok"
      end
      "#{seq}\x00#{body}#{EOD}"
    end
    c.instance_variable_set(:@socket, sock)
    c.instance_variable_set(:@connected, true)
    c.instance_variable_set(:@timeout, 1)
    c.instance_variable_set(:@seq, 0)
    c
  end

  # -- 1. CIA sign-on ---------------------------------------------------------

  def test_a_rejected_cia_signon_logs_cianbrpc_auth_as_an_error_without_the_codes
    install_logger
    c = cia_signon_client(auth_reply: AUTH_BAD)
    error = assert_raises(RpmsRpc::Error) { c.authenticate(ACCESS, VERIFY) }
    auth = log_entries.select { |e| e.include?('rpc="CIANBRPC AUTH"') }
    assert_equal 1, auth.size, log_entries.inspect
    assert_entry auth.first, rpc: "CIANBRPC AUTH", context: :any, outcome: "error", error: error.class.name
    refute_leaks log_entries, [ ACCESS, VERIFY ]
  end

  def test_a_cia_signon_transport_error_logs_cianbrpc_auth_and_not_the_codes
    install_logger
    c = cia_signon_client(raise_on_read: Errno::ECONNRESET)
    error = assert_raises(RpmsRpc::Client::ConnectionError) { c.authenticate(ACCESS, VERIFY) }
    auth = log_entries.select { |e| e.include?('rpc="CIANBRPC AUTH"') }
    assert_equal 1, auth.size, log_entries.inspect
    assert_entry auth.first, rpc: "CIANBRPC AUTH", context: :any, outcome: "error", error: error.class.name
    refute_leaks log_entries, [ ACCESS, VERIFY ]
  end

  def test_a_successful_cia_signon_logs_auth_once_and_each_later_call_once
    install_logger
    c = cia_signon_client
    result = c.authenticate(ACCESS, VERIFY)
    assert result[:success]
    auth = log_entries.select { |e| e.include?('rpc="CIANBRPC AUTH"') }
    assert_equal 1, auth.size, log_entries.inspect
    assert_entry auth.first, rpc: "CIANBRPC AUTH", context: :any
    # Whatever else sign-on sends over the wire is logged once per frame, as ok.
    rpcs = log_entries.map { |e| parse(e)[:rpc] }
    assert_equal rpcs.uniq.size, rpcs.size, "an RPC logged twice: #{rpcs.inspect}" unless rpcs.count("CIANBRPC AUTH") == 1 && rpcs.size == 1
    assert(log_entries.all? { |e| e.include?("outcome=ok") })
    refute_leaks log_entries, [ ACCESS, VERIFY ]
  end

  # -- 2. entry building must not change the call -----------------------------

  BAD_NAME = "ZZ\xFFNAME".dup.force_encoding("UTF-8")
  BAD_CONTEXT = "CTX\xFFBAD".dup.force_encoding("UTF-8")

  def test_an_invalid_byte_rpc_name_does_not_change_the_return_value_and_is_logged_with_question_marks
    RpmsRpc.reset!
    bare = build(:xwb, reply: ok_reply(:xwb)).call_rpc_raw(BAD_NAME, "1")
    install_logger
    logged = build(:xwb, reply: ok_reply(:xwb)).call_rpc_raw(BAD_NAME, "1")
    assert_equal bare, logged
    assert_equal 1, log_entries.size
    assert_includes log_entries.first, 'rpc="ZZ?NAME"'
    assert log_entries.first.valid_encoding?
    refute_includes log_entries.first, "\n"
  end

  def test_an_invalid_byte_rpc_name_still_raises_rpc_error_not_argument_error
    install_logger
    assert_raises(RpmsRpc::Client::RpcError) { build(:xwb, reply: error_reply(:xwb)).call_rpc(BAD_NAME, "1") }
    assert_equal 1, log_entries.size
    assert_includes log_entries.first, "ZZ?NAME"
    assert_includes log_entries.first, "error=RpmsRpc::Client::RpcError"
  end

  def test_an_invalid_byte_context_is_logged_with_question_marks_and_the_call_is_unchanged
    install_logger
    c = build(:xwb, reply: ok_reply(:xwb), context: BAD_CONTEXT)
    refute_nil c.call_rpc_raw("ORWPT ID INFO", "1")
    assert_equal 1, log_entries.size
    assert_includes log_entries.first, 'context="CTX?BAD"'
    error_client = build(:xwb, reply: error_reply(:xwb), context: BAD_CONTEXT)
    assert_raises(RpmsRpc::Client::RpcError) { error_client.call_rpc("ORWPT ID INFO", "1") }
    assert_equal 2, log_entries.size
    assert_includes log_entries.last, 'context="CTX?BAD"'
  end

  # -- 3. the context the call ran under; no lock wait in the duration --------

  def test_the_entry_names_the_context_the_call_ran_under_and_excludes_the_lock_wait
    install_logger
    c = build(:xwb, reply: "\x00\x001\x04", context: "OR CPRS GUI CHART")
    c.instance_variable_set(:@authenticated, true)
    signal = Queue.new
    b = Thread.new { c.with_context("OTHER OPTION") { signal << :in; sleep 0.3 } }
    signal.pop
    c.call_rpc("ORWPT ID INFO", "1")
    b.join
    entry = log_entries.find { |e| e.include?('rpc="ORWPT ID INFO"') }
    refute_nil entry, log_entries.inspect
    assert_entry entry, rpc: "ORWPT ID INFO", context: "OR CPRS GUI CHART"
    assert_operator Float(parse(entry)[:duration]), :<, 200.0, "the wait for the wire lock is not call time"
  end

  # -- 4. a logger raising a non-StandardError --------------------------------

  class ScriptErrorLogger
    def info(_m) = raise(NotImplementedError, "no")
    def warn(_m) = raise(NotImplementedError, "no")
  end

  def test_a_logger_raising_not_implemented_error_does_not_change_the_call
    %i[cia xwb bmx].each do |kind|
      RpmsRpc.reset!
      expected = build(kind, reply: ok_reply(kind)).call_rpc("ORWPT ID INFO", DFN).to_a
      RpmsRpc.logger = ScriptErrorLogger.new
      assert_equal expected, build(kind, reply: ok_reply(kind)).call_rpc("ORWPT ID INFO", DFN).to_a, kind.to_s
      assert_raises(RpmsRpc::Client::RpcError) { build(kind, reply: error_reply(kind)).call_rpc("ORWPT ID INFO", DFN) }
    end
  end

  # -- 5. non-StandardError outcomes are logged -------------------------------

  def test_a_timeout_error_is_logged_and_the_guard_is_clear_afterwards
    install_logger
    c = build(:xwb, reply: ok_reply(:xwb))
    sock = c.instance_variable_get(:@socket)
    sock.define_singleton_method(:recv) { |_n| sleep 1; "" }
    assert_raises(Timeout::Error) { Timeout.timeout(0.1) { c.call_rpc("SLOW RPC", "1") } }
    assert_equal 1, log_entries.size, log_entries.inspect
    assert_equal :warn, @log.entries.first.first
    assert_entry log_entries.first, rpc: "SLOW RPC", context: :any, outcome: "error", error: parse(log_entries.first)[:error]
    refute_empty parse(log_entries.first)[:error].to_s
    follow = build(:xwb, reply: ok_reply(:xwb))
    follow.call_rpc("ORWPT ID INFO", "1")
    assert_equal 2, log_entries.size, "the once-per-call guard must be clear after the timeout"
    assert_entry log_entries.last, rpc: "ORWPT ID INFO"
  end

  # -- 6. anonymous exception classes ------------------------------------------

  def test_an_anonymous_exception_class_logs_a_named_ancestor
    install_logger
    anon = Class.new(RpmsRpc::Client::RpcError)
    assert_nil anon.name
    c = build(:xwb, raise_on_read: anon)
    assert_raises(anon) { c.call_rpc("ORWPT ID INFO", "1") }
    assert_equal 1, log_entries.size, log_entries.inspect
    value = parse(log_entries.first)[:error]
    refute_empty value.to_s
    assert_match(/\A[A-Z][\w:]*\z/, value)
    assert_equal "RpmsRpc::Client::RpcError", value
  end

  # -- 7. the guard is per client ---------------------------------------------

  def test_a_call_on_another_client_inside_a_call_is_logged_too
    install_logger
    inner = build(:xwb, reply: ok_reply(:xwb))
    outer = build(:xwb, reply: ok_reply(:xwb))
    sock = outer.instance_variable_get(:@socket)
    sock.define_singleton_method(:recv) do |n|
      inner.call_rpc("INNER RPC", "1")
      super(n)
    end
    outer.call_rpc("OUTER RPC", "1")
    assert_equal %w[INNER\ RPC OUTER\ RPC], log_entries.map { |e| parse(e)[:rpc] }
  end
end
