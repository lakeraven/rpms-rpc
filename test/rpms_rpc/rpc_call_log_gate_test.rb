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

# rpms-rpc#1061, gate round 2.
class RpcCallLogGate2Test < Minitest::Test
  include RpcCallLogHelpers

  def setup = RpmsRpc.reset!
  def teardown = RpmsRpc.reset!

  # Records an entry only once its (slow) write has finished.
  class SlowLogger
    attr_reader :entries

    def initialize = @entries = []
    def info(m) = (sleep 0.5; @entries << [ :info, m ])
    def warn(m) = (sleep 0.5; @entries << [ :warn, m ])
  end

  class BareExceptionLogger
    def info(_m) = raise(Exception, "boom") # rubocop:disable Lint/RaiseException
    def warn(_m) = raise(Exception, "boom") # rubocop:disable Lint/RaiseException
  end

  # -- 1. asynchronous exceptions during the logger write are not swallowed ----

  def test_a_timeout_arriving_during_the_logger_write_is_still_raised_after_the_write
    logger = SlowLogger.new
    RpmsRpc.logger = logger
    c = build(:xwb, reply: ok_reply(:xwb))
    assert_raises(Timeout::Error) do
      Timeout.timeout(0.1, Timeout::Error) { c.call_rpc("ORWPT ID INFO", "1"); sleep 1; :ran }
    end
    assert_equal 1, logger.entries.size, "the write completes; the exception is delivered after it"
    assert_equal :info, logger.entries.first.first
    assert_entry logger.entries.first.last, rpc: "ORWPT ID INFO"
  end

  def test_an_async_raise_during_the_logger_write_ends_the_thread_with_that_exception
    logger = SlowLogger.new
    RpmsRpc.logger = logger
    c = build(:xwb, reply: ok_reply(:xwb))
    t = Thread.new do
      Thread.current.report_on_exception = false
      c.call_rpc("ORWPT ID INFO", "1")
      :finished
    end
    sleep 0.2 # inside the logger's 0.5 s write
    t.raise(RuntimeError, "async")
    error = assert_raises(RuntimeError) { t.value }
    assert_equal "async", error.message
    assert_equal 1, logger.entries.size
    assert_entry logger.entries.first.last, rpc: "ORWPT ID INFO"
  end

  # -- 2. a reply the client itself rejects is not logged ok -------------------

  def signon_socket(av_reply)
    Socket.new do |w|
      if w.include?("XUS AV CODE") then av_reply
      elsif w.include?("XUS SIGNON SETUP") then "\x00\x00OK\x04"
      else "\x00\x000\x04"
      end
    end
  end

  def assert_one_rejected_av_code(kind)
    install_logger
    c = build(kind, reply: "")
    c.instance_variable_set(:@socket, signon_socket("\x00\x000\r\n0\r\n0\r\nWRONGREPLYSECRET\x04"))
    assert_raises(RpmsRpc::Client::AuthenticationError) { c.authenticate(ACCESS, VERIFY) }
    av = @log.entries.select { |_, m| m.include?('rpc="XUS AV CODE"') }
    assert_equal 1, av.size, log_entries.inspect
    assert_equal :warn, av.first.first
    assert_entry av.first.last, rpc: "XUS AV CODE", context: :any, outcome: "error", error: "RpmsRpc::Client::AuthenticationError"
    refute_leaks log_entries, [ ACCESS, VERIFY, "WRONGREPLYSECRET", "Authentication failed" ]
  end

  def test_an_xwb_signon_rejected_by_the_client_logs_xus_av_code_as_an_error
    assert_one_rejected_av_code(:xwb)
  end

  def test_a_bmx_signon_rejected_by_the_client_logs_xus_av_code_as_an_error
    assert_one_rejected_av_code(:bmx)
  end

  def test_a_cia_signon_whose_identity_read_errors_logs_viminfo_as_an_error
    install_logger
    c = RpmsRpc::CiaClient.new
    sock = Socket.new do |w|
      seq = w.byteslice(6, 1)
      if w.include?("CIANBRPC AUTH")
        "#{seq}\x000\r\n7^DEMO.EXAMPLE.ORG^DEMO CLINIC\r\n\r\nGood evening USER,DEMO\r\n#{EOD}"
      else
        "#{seq}\x01VIMINFOERRSECRET#{EOD}"
      end
    end
    c.instance_variable_set(:@socket, sock)
    c.instance_variable_set(:@connected, true)
    c.instance_variable_set(:@timeout, 1)
    c.instance_variable_set(:@seq, 0)
    assert_raises(RpmsRpc::Client::AuthenticationError) { c.authenticate(ACCESS, VERIFY) }
    vim = @log.entries.select { |_, m| m.include?('rpc="CIAVCXUS VIMINFO"') }
    assert_equal 1, vim.size, log_entries.inspect
    assert_equal :warn, vim.first.first
    assert_entry vim.first.last, rpc: "CIAVCXUS VIMINFO", context: :any, outcome: "error", error: parse(vim.first.last)[:error]
    assert_match(/\ARpmsRpc::Client::\w+\z/, parse(vim.first.last)[:error])
    refute_leaks log_entries, [ ACCESS, VERIFY, "VIMINFOERRSECRET" ]
  end

  def test_an_xwb_context_bind_the_broker_refuses_logs_create_context_as_an_error
    install_logger
    c = build(:xwb, reply: "\x00\x000\x04", context: "OR CPRS GUI CHART")
    c.instance_variable_set(:@authenticated, true)
    error = assert_raises(RpmsRpc::Client::ContextBindRefusedError) { c.create_context("OTHER OPTION") }
    ctx = @log.entries.select { |_, m| m.include?('rpc="XWB CREATE CONTEXT"') }
    assert_equal 1, ctx.size, log_entries.inspect
    assert_equal :warn, ctx.first.first
    assert_entry ctx.first.last, rpc: "XWB CREATE CONTEXT", context: :any, outcome: "error", error: error.class.name
    refute_includes ctx.first.last, "OTHER OPTION"
  end

  # -- 3. a logger raising a bare Exception ------------------------------------

  def test_a_logger_raising_a_bare_exception_does_not_change_the_call
    %i[cia xwb bmx].each do |kind|
      RpmsRpc.reset!
      expected = build(kind, reply: ok_reply(kind)).call_rpc("ORWPT ID INFO", DFN).to_a
      RpmsRpc.logger = BareExceptionLogger.new
      assert_equal expected, build(kind, reply: ok_reply(kind)).call_rpc("ORWPT ID INFO", DFN).to_a, kind.to_s
      assert_raises(RpmsRpc::Client::RpcError) { build(kind, reply: error_reply(kind)).call_rpc("ORWPT ID INFO", DFN) }
    end
  end
end

# rpms-rpc#1061, gate round 3: the call log never overrides the caller's interrupt mask.
class RpcCallLogGate3Test < Minitest::Test
  include RpcCallLogHelpers

  def setup = RpmsRpc.reset!
  def teardown = RpmsRpc.reset!

  # An XWB client whose socket blocks `delay` seconds per read and answers
  # "REPLY-FOR-CALL-<n>" for the nth frame.
  def slow_client(delay: 0.2)
    c = build(:xwb, reply: "")
    n = 0
    sock = Socket.new { "\x00\x00REPLY-FOR-CALL-#{n += 1}\x04" }
    sock.define_singleton_method(:recv) do |len|
      sleep delay
      super(len)
    end
    c.instance_variable_set(:@socket, sock)
    c
  end

  # Runs a call under the caller's RuntimeError => :never mask in a thread,
  # raises into it while it reads, and returns [reply, error rescued outside the mask].
  def masked_call(client, early: false)
    ready = Queue.new
    t = Thread.new do
      Thread.current.report_on_exception = false
      reply = nil
      rescued = nil
      begin
        Thread.handle_interrupt(RuntimeError => :never) do
          Thread.current.raise(RuntimeError, "early") if early
          ready << :go
          reply = client.call_rpc_raw("ORWPT ID INFO", "1")
        end
        sleep 0.05 # a pending interrupt is delivered at the latest here
      rescue RuntimeError => e
        rescued = e.message
      end
      [ reply, rescued ]
    end
    ready.pop
    t.raise(RuntimeError, "async") unless early
    t.value
  end

  def assert_masked_call_completes(client, expected_error)
    reply, rescued = masked_call(client, early: expected_error == "early")
    assert_equal "REPLY-FOR-CALL-1", reply, "a call under the caller's mask must complete with its own reply"
    assert_equal expected_error, rescued, "the interrupt is delivered after the masked block exits"
    assert_equal "REPLY-FOR-CALL-2", client.call_rpc_raw("ORWPT ID INFO", "1"), "no cross-reply on the next call"
  end

  def test_a_masked_call_with_a_logger_completes_and_logs_once
    install_logger
    assert_masked_call_completes(slow_client, "async")
    assert_equal 2, log_entries.size
    assert_entry log_entries.first, rpc: "ORWPT ID INFO"
    assert_equal :info, @log.entries.first.first
  end

  def test_a_masked_call_with_no_logger_behaves_the_same_control
    assert_nil RpmsRpc.logger
    assert_masked_call_completes(slow_client, "async")
  end

  def test_an_interrupt_already_pending_under_the_callers_mask_does_not_stop_a_logged_call
    install_logger
    assert_masked_call_completes(slow_client(delay: 0.01), "early")
    assert_equal 2, log_entries.size
    assert_entry log_entries.first, rpc: "ORWPT ID INFO"
  end

  def test_an_interrupt_already_pending_under_the_callers_mask_control_with_no_logger
    assert_masked_call_completes(slow_client(delay: 0.01), "early")
  end
end
