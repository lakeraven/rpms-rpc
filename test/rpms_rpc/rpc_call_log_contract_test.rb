# frozen_string_literal: true

require_relative "rpc_call_log_test"
require "timeout"

# rpms-rpc#1061 amendment: pins the documented logger contract. The entry is
# written with asynchronous interrupts deferred, so an interrupt aimed at the
# calling thread (Timeout, Thread#raise) while the logger is writing is
# delivered after the write, from the RPC call. A logger must therefore not
# use Timeout, and the docs must say so.
class RpcCallLogContractTest < Minitest::Test
  include RpcCallLogHelpers

  ROOT = File.expand_path("../..", __dir__)

  class Interrupted < StandardError; end

  def setup = RpmsRpc.reset!
  def teardown = RpmsRpc.reset!

  def xwb_client = build(:xwb, reply: ok_reply(:xwb))

  # A Thread#raise sent while the logger is writing neither interrupts the
  # write nor is lost: it is delivered from the call once the write returns.
  def test_a_thread_raise_during_the_logger_write_is_deferred_then_delivered_from_the_call
    entered = Queue.new
    release = Queue.new
    completed = []
    logger = Class.new(RpcCallLogHelpers::Capture) do
      define_method(:info) do |message|
        entered << true
        release.pop
        completed << message
        super(message)
      end
    end.new
    install_logger(logger)
    client = xwb_client

    worker = Thread.new do
      Thread.current.report_on_exception = false
      client.call_rpc("ORWPT ID INFO", "1")
      :returned
    end
    entered.pop
    worker.raise(Interrupted, "async")
    release << true

    error = assert_raises(Interrupted) { worker.value }
    assert_equal "async", error.message
    assert_equal 1, completed.size, "the logger's write must run to completion"
    assert_equal 1, log_entries.size
    assert_entry log_entries.first, rpc: "ORWPT ID INFO", outcome: "ok"
    assert(error.backtrace.any? { |l| l.include?("client.rb") }, "delivered from the RPC call: #{error.backtrace.first(5).inspect}")
  end

  # A logger that wraps its own write in Timeout.timeout does not get its timer
  # fired inside the logger; the timeout escapes from the RPC call instead.
  def test_a_logger_that_uses_timeout_has_its_timeout_raised_from_the_rpc_call_not_inside_the_logger
    finished = []
    logger = Class.new(RpcCallLogHelpers::Capture) do
      define_method(:info) do |message|
        Timeout.timeout(0.05) { sleep 0.3 }
        finished << :slept_through
        super(message)
      end
    end.new
    install_logger(logger)
    client = xwb_client

    # Ruby 4.0's timeout delivers Timeout::ExitException (an Exception, not a
    # StandardError) to a thread whose timeout block has already been left.
    error = assert_raises(Timeout::ExitException) { client.call_rpc("ORWPT ID INFO", "1") }
    assert_equal [ :slept_through ], finished, "the logger's own timer must not fire inside the logger"
    assert_equal 1, log_entries.size, "the write completed and was recorded"
    assert_kind_of Exception, error
  end

  # -- documentation ----------------------------------------------------------

  def test_the_logger_comment_in_core_says_a_logger_must_not_use_timeout
    comment = File.read(File.join(ROOT, "lib/rpms_rpc/core.rb"))[/((?:^\s*#.*\n)+)\s*attr_accessor :logger/, 1]
    refute_nil comment, "no comment block above attr_accessor :logger"
    assert_match(/must not/i, comment)
    assert_match(/Timeout/, comment)
  end

  def test_the_readme_logging_section_says_a_logger_must_not_use_timeout
    readme = File.read(File.join(ROOT, "README.md"))
    section = readme[/^### Logging\n(.*?)(?=^#{'#'}{1,3} )/m, 1]
    refute_nil section, "no ### Logging section"
    assert_match(/must not[^.]*Timeout|Timeout[^.]*must not/im, section)
  end
end
