# frozen_string_literal: true

require "minitest/autorun"
$LOAD_PATH.unshift(File.expand_path("../../lib", __dir__))
require "rpms_rpc/client"
require_relative "../../tools/rpc_coverage/wire_trace"
require_relative "../rpms_rpc/captured_replies"

# rpc:live's wire trace (rpms-rpc#335 AC6): a transport error on either call path is evidence.
class RpcCoverageWireTraceTest < Minitest::Test
  class FakeClient
    def call_rpc_raw(_name, *_params) = raise(RpmsRpc::Client::RpcTimeoutError, "timed out after 30s")
    def call_rpc_global_array_raw(_name, *_params) = raise(RpmsRpc::Client::RpcTimeoutError, "timed out after 30s")
  end
  FakeClient.prepend(RpcCoverage::WireTrace)

  # CiaClient itself, traced as live_runner.rb traces it, reading a captured reply from a socket that
  # hands back those bytes and then the broker's end of data.
  class TracedCiaClient < RpmsRpc::CiaClient
    prepend RpcCoverage::WireTrace
  end

  class ReplySocket
    def initialize(reply) = (@reads = [ reply, RpmsRpc::Client::EOD ].map(&:b))
    def recv(_n) = @reads.shift || ""
    def write(str) = str.bytesize
    def flush; end
    def close = @closed = true
    def closed? = !!@closed
    def setsockopt(*); end
  end

  def setup
    RpcCoverage::WireTrace.log.clear
  end

  def traced_client(reply)
    client = TracedCiaClient.new(host: "127.0.0.1", port: 9100)
    client.instance_variable_set(:@socket, ReplySocket.new(reply))
    client.instance_variable_set(:@connected, true)
    client.instance_variable_set(:@timeout, 5)
    client.instance_variable_set(:@seq, reply.byteslice(0).to_i - 1) # the next frame is the one the reply echoes
    client
  end

  def test_a_timeout_on_the_global_array_path_is_logged_as_a_transport_error
    assert_raises(RpmsRpc::Client::RpcTimeoutError) { FakeClient.new.call_rpc_global_array_raw("AMHG GET VISITS", "x") }
    entry = RpcCoverage::WireTrace.log.last
    assert_equal "AMHG GET VISITS", entry[:rpc]
    assert_equal :transport_error, entry[:reply]
    assert_match(/RpcTimeoutError/, entry[:detail])
  end

  def test_a_timeout_on_the_plain_path_is_logged_as_a_transport_error
    assert_raises(RpmsRpc::Client::RpcTimeoutError) { FakeClient.new.call_rpc_raw("ORQQPL LIST", "1") }
    assert_equal :transport_error, RpcCoverage::WireTrace.log.last[:reply]
  end

  # AMHG GET HEALTH SUMMARY answering the broker's \x01 error (bh-health-summary-error.yml). The
  # global-array call raises it, and the trace has already recorded it as an error with its text, so
  # rpc:live's evidence lists the RPC as errored instead of leaving it out (rpms-rpc#957).
  def test_an_error_the_global_array_call_raises_is_recorded_with_its_reply
    client = traced_client(CapturedReplies.raw("bh-health-summary-error", "health_summary_error"))

    error = assert_raises(RpmsRpc::Client::RpcMError) do
      client.call_rpc_global_array("AMHG GET HEALTH SUMMARY", "990017|ADULT REGULAR")
    end

    assert_match(/QUIT\^%ZIS6, Attempt to USE an I\/O device which has not been opened/, error.message)
    detail = "1 The server has reported the following error:  QUIT^%ZIS6, Attempt to USE an I/O device which has not " \
             "been opened,150373090,-%YDB-E-IONOTOPEN  A detailed log o"
    assert_equal [ { rpc: "AMHG GET HEALTH SUMMARY", reply: :error, detail: detail } ], RpcCoverage::WireTrace.log
  end

  # The same read answering its summary on another build (bh-print-displays.yml): the same path records
  # data and returns the reply, though the summary's text is a report like the error's.
  def test_a_global_array_reply_that_is_data_is_recorded_as_data
    raw = CapturedReplies.raw("bh-print-displays", "health_summary/1")
    client = traced_client(raw)

    reply = client.call_rpc_global_array("AMHG GET HEALTH SUMMARY", "990017|ADULT REGULAR")

    assert_equal raw, reply.to_s.b
    assert_equal [ { rpc: "AMHG GET HEALTH SUMMARY", reply: :data, detail: raw.bytesize - 2 } ], RpcCoverage::WireTrace.log
  end

  def test_reply_flag_bytes_classify_data_error_and_no_data
    assert_equal [ :data, 2 ], RpcCoverage::WireTrace.classify("5\x00ab")
    assert_equal :error, RpcCoverage::WireTrace.classify("5\x01denied").first
    assert_equal [ :no_data, 0 ], RpcCoverage::WireTrace.classify("5")
  end

  # The case runner's two byte strings (rpms-rpc#1033). The broker writes the \x00 ack before the rows,
  # so an M error while it streams them follows the ack (#414). A late error is an error with its text,
  # never data that counts toward the coverage number.
  def test_an_error_after_the_data_ack_is_an_error_not_data
    assert_equal [ :error, "1 The server has reported an error" ],
                 RpcCoverage::WireTrace.classify("3\x00partial\x011 The server has reported an error".b)
  end

  # A byte after the sequence echo that is neither flag is no reply the broker writes: it is malformed,
  # not no_data, and the record says which byte it was.
  def test_a_byte_that_is_no_flag_is_malformed_not_no_data
    RpcCoverage::WireTrace.record("ORWPT LIST ALL", "3\x02unexpected".b)
    entry = RpcCoverage::WireTrace.log.last
    assert_equal :malformed, entry[:reply]
    assert_match(/0x02/, entry[:detail])
  end
end
