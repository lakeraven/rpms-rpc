# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/order"
require_relative "../captured_replies"

# The signing dialog's print and order check reads VueCentric makes, on the
# replies the YottaDB demo release sent as the provider
# (test/fixtures/captured_replies/order-print-check-reads.yml, recorded as
# flows), replayed through CiaClient's own reads. The round trip is
# test/live/order_print_check_reads_live_test.rb.
class OrderPrintCheckReadsTest < Minitest::Test
  SLUG = "order-print-check-reads"
  Order = RpmsRpc::Order
  NONE = { prompt: :none, device: nil }.freeze

  def teardown
    RpmsRpc.reset!
  end

  def replay(flow, script = CapturedReplies.flow_script(SLUG, flow))
    @client = CapturedReplies::ReplayCiaClient.new(script)
    RpmsRpc.configure { |cfg| cfg.client = @client }
    result = yield
    sent = @client.calls.reject { |c| c[:rpc] == :create_context }.map { |c| [ c[:rpc], c[:params] ] }
    assert_equal CapturedReplies.flow_calls(SLUG, flow), sent, "#{flow}: what the gem sent"
    result
  end

  def test_what_prints_for_the_patients_released_and_signed_orders
    released = replay("print_released") { Order.copies_to_print(2, 3, { "4;1" => :released }) }
    assert_equal({ chart: NONE, label: NONE, requisition: NONE, work_copy: NONE }, released[:copies])
    assert_equal [ { order_id: "4;1", chart: false, label: false, requisition: false, service: true, work_copy: false } ], released[:orders]
    assert_equal [ "3", "E", { "1" => "4;1^R" } ], CapturedReplies.flow_calls(SLUG, "print_released").last.last

    signed = replay("print_signed") { Order.copies_to_print(2, 3, { "4;1" => :signed }) }
    assert_equal [ { order_id: "4;1", chart: false, label: false, requisition: false, service: false, work_copy: false } ], signed[:orders]

    assert_nil replay("print_other_patient") { Order.copies_to_print(4, 3, { "4;1" => :released }) }
    assert_equal [ "ORWORR AGET" ], CapturedReplies.flow_calls(SLUG, "print_other_patient").map(&:first)
  end

  # A location whose parameters prompt for copies names each prompt and its
  # default device; an order that prints a work copy carries the sixth piece.
  def test_prompts_devices_and_a_work_copy_are_read_by_piece
    script = CapturedReplies.flow_script(SLUG, "print_released")
                            .merge("ORWD2 DEVINFO" => [ "6\x001^0^*^2^12;CHART PRINTER^^^9;WORK PRINTER\r4;1^1^^^1^1\r".b ])
    got = replay("print_released", script) { Order.copies_to_print(2, 3, { "4;1" => :released }) }
    assert_equal({ chart: { prompt: :prompt_with_device, device: "12;CHART PRINTER" }, label: { prompt: :auto, device: nil },
                   requisition: NONE, work_copy: { prompt: :prompt_only, device: "9;WORK PRINTER" } }, got[:copies])
    assert_equal [ { order_id: "4;1", chart: true, label: false, requisition: false, service: true, work_copy: true } ], got[:orders]
  end

  def test_the_order_checks_a_dialog_shows_as_it_opens
    assert_equal [ "Patient >65. Renal Results: <Results Not Found>" ], replay("display_over_65") { Order.display_checks(990_034, "PSO") }
    assert_equal [], replay("display_none") { Order.display_checks(2, "PSO") }
  end

  def test_the_order_checks_of_the_patients_new_orders_on_release
    assert_equal [], replay("session_unreleased") { Order.session_checks(4, [ "1;1" ]) }
    assert_equal [ "4", { "1" => "1;1" } ], CapturedReplies.flow_calls(SLUG, "session_unreleased").last.last
    assert_nil replay("session_other_patient") { Order.session_checks(2, [ "1" ]) }
    assert_equal [ "ORWORR AGET" ], CapturedReplies.flow_calls(SLUG, "session_other_patient").map(&:first)

    script = CapturedReplies.flow_script(SLUG, "session_unreleased")
                            .merge("ORWDXC SESSION" => [ "6\x001;1^23^1^Duplicate order: AMBULATE^ x2\r".b ])
    got = replay("session_unreleased", script) { Order.session_checks(4, [ "1" ]) }
    assert_equal [ { order_id: "1;1", check_ien: 23, danger: :high, text: "Duplicate order: AMBULATE^ x2" } ], got
  end

  # A reply that is not the routine's raises rather than reading as an
  # answer: each flow's own replies, with the read's reply replaced.
  def test_a_reply_that_is_not_the_routines_raises
    {
      [ "print_released", "ORWD2 DEVINFO", "6\x00Y^0^0\r4;1^^^^1\r" ] => -> { Order.copies_to_print(2, 3, { "4;1" => :released }) },
      [ "print_released", "ORWD2 DEVINFO", "6\x00*^*^*^*\r4;1^^^^2\r" ] => -> { Order.copies_to_print(2, 3, { "4;1" => :released }) },
      [ "session_unreleased", "ORWDXC SESSION", "6\x001;1^23^4^Duplicate order\r" ] => -> { Order.session_checks(4, [ "1;1" ]) },
      [ "session_unreleased", "ORWDXC SESSION", "6\x001;1^^1^Duplicate order\r" ] => -> { Order.session_checks(4, [ "1;1" ]) }
    }.each do |(flow, rpc, reply), read|
      script = CapturedReplies.flow_script(SLUG, flow).merge(rpc => [ reply.b ])
      RpmsRpc.configure { |cfg| cfg.client = CapturedReplies::ReplayCiaClient.new(script) }
      assert_raises(RpmsRpc::Client::RpcError, "#{rpc} answered #{reply.inspect}") { read.call }
    end
  end

  # Nothing is sent for an argument that cannot be one.
  def test_nothing_is_sent_for_an_argument_that_is_not_one
    @client = CapturedReplies::ReplayCiaClient.new({})
    RpmsRpc.configure { |cfg| cfg.client = @client }
    assert_nil Order.copies_to_print(2, 3, {})
    assert_nil Order.copies_to_print(2, 3, { "4;1" => :printed })
    assert_nil Order.copies_to_print(2, 3, { "4^1" => :released })
    assert_nil Order.copies_to_print(2, "3^1", { "4;1" => :released })
    assert_nil Order.copies_to_print(2, 3, { "4;1" => :released }, nature: "e^")
    assert_nil Order.display_checks(2, "pso")
    assert_nil Order.display_checks("0", "PSO")
    assert_nil Order.session_checks(4, [])
    assert_nil Order.session_checks(4, [ "1;x" ])
    assert_empty @client.calls
  end
end
