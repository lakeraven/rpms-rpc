# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc/core"
require "rpms_rpc/xwb_client"

# RpmsRpc::CallLog internals beyond the #1061 spec: field cleaning and the
# per-thread depth guard.
class CallLogTest < Minitest::Test
  class Capture
    attr_reader :messages

    def initialize = @messages = Queue.new
    def info(message) = @messages << message
    def warn(message) = @messages << message
  end

  class Stub
    attr_accessor :current_context
  end

  def setup = RpmsRpc.logger = (@log = Capture.new)
  def teardown = RpmsRpc.reset!

  def entries = Array.new(@log.messages.size) { @log.messages.pop }

  def test_quotes_and_control_characters_are_replaced_so_an_entry_stays_one_line
    client = Stub.new
    client.current_context = "CTX\"\r\nx"
    RpmsRpc::CallLog.around(client, "A\" outcome=ok\nB") { :ok }
    entry = entries.first
    assert_equal 'rpms_rpc.call rpc="A? outcome=ok?B" context="CTX???x"', entry[/\A.*context="[^"]*"/]
  end

  def test_a_client_without_current_context_logs_none
    RpmsRpc::CallLog.around(Object.new, "X") { :ok }
    assert_includes entries.first, 'context="none"'
  end

  def test_the_depth_guard_is_per_thread_and_reset_after_an_error
    inner = nil
    client = Stub.new
    RpmsRpc::CallLog.around(client, "OUTER") do
      Thread.new { RpmsRpc::CallLog.around(client, "OTHER") { :ok } }.join
      inner = RpmsRpc::CallLog.around(client, "NESTED") { :inner }
    end
    assert_equal :inner, inner
    assert_raises(RuntimeError) { RpmsRpc::CallLog.around(Stub.new, "FAILS") { raise "boom" } }
    RpmsRpc::CallLog.around(Stub.new, "AFTER") { :ok }
    names = entries.map { |e| e[/rpc="([^"]*)"/, 1] }
    assert_equal %w[OTHER OUTER FAILS AFTER], names
  end

  def test_only_defined_wire_methods_are_wrapped
    refute RpmsRpc::XwbClient.method_defined?(:call_rpc_global_array)
    assert RpmsRpc::XwbClient.method_defined?(:call_rpc_lines)
  end
end
