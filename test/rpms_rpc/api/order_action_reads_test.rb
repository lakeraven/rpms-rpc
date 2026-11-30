# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/order"
require "rpms_rpc/api/medication"
require_relative "../captured_replies"

# The order action reads VueCentric makes, on the replies the IRIS release
# sent as the provider (test/fixtures/captured_replies/order-action-reads.yml,
# recorded as flows), replayed through CiaClient's own reads. The round trip
# is test/live/order_action_reads_live_test.rb.
class OrderActionReadsTest < Minitest::Test
  SLUG = "order-action-reads"
  Order = RpmsRpc::Order
  Medication = RpmsRpc::Medication

  def teardown
    RpmsRpc.reset!
  end

  def replay(flow)
    @client = CapturedReplies::ReplayCiaClient.new(CapturedReplies.flow_script(SLUG, flow))
    RpmsRpc.configure { |cfg| cfg.client = @client }
    result = yield
    sent = @client.calls.reject { |c| c[:rpc] == :create_context }.map { |c| [ c[:rpc], c[:params] ] }
    assert_equal CapturedReplies.flow_calls(SLUG, flow), sent, "#{flow}: what the gem sent"
    result
  end

  def test_whether_an_action_may_be_taken_on_one_of_the_patients_orders
    assert_equal({ valid: true, reason: nil }, replay("action_valid") { Order.action_validity(99_902, 4, :discontinue, 206) })
    assert_equal [ "4", "DC", "206" ], CapturedReplies.flow_calls(SLUG, "action_valid").last.last

    assert_equal({ valid: false, reason: "Orders not on hold cannot be released!" },
                 replay("action_refused") { Order.action_validity(99_902, "4;2", "release_hold", 206) })

    assert_nil replay("action_other_patient") { Order.action_validity(4, 4, :discontinue, 206) }
    assert_equal [ "ORWORR AGET" ], CapturedReplies.flow_calls(SLUG, "action_other_patient").map(&:first)
  end

  def test_whether_one_of_the_patients_orders_requires_a_signature
    assert replay("signature_required") { Order.signature_required?(99_902, 4) }
    assert_nil replay("signature_other_patient") { Order.signature_required?(4, 4) }
    assert_equal [ "ORWORR AGET" ], CapturedReplies.flow_calls(SLUG, "signature_other_patient").map(&:first)
  end

  def test_the_requesting_physician_cancelled_reason_and_a_drugs_messages
    assert_equal 14, replay("cancelled_reason") { Order.requesting_physician_cancelled_reason_ien }
    assert_equal({ message: nil, special_handling: nil }, replay("drug_message") { Medication.drug_message(1) })
  end

  # A reply that is not the routine's raises rather than reading as an
  # answer: each flow's own replies, with the read's reply replaced. A drug's
  # message reads both pieces.
  def test_a_reply_that_is_not_the_routines_raises
    {
      [ "signature_required", "ORWD1 SIG4ONE", "6\x00Y" ] => -> { Order.signature_required?(99_902, 4) },
      [ "cancelled_reason", "ORWDXA DCREQIEN", "5\x00-1" ] => -> { Order.requesting_physician_cancelled_reason_ien },
      [ "drug_message", "ORWDPS32 DRUGMSG", "5\x00TAKE WITH FOOD" ] => -> { Medication.drug_message(1) }
    }.each do |(flow, rpc, reply), read|
      script = CapturedReplies.flow_script(SLUG, flow).merge(rpc => [ reply.b ])
      RpmsRpc.configure { |cfg| cfg.client = CapturedReplies::ReplayCiaClient.new(script) }
      assert_raises(RpmsRpc::Client::RpcError, "#{rpc} answered #{reply.inspect}") { read.call }
    end

    script = CapturedReplies.flow_script(SLUG, "drug_message").merge("ORWDPS32 DRUGMSG" => [ "5\x00TAKE WITH FOOD^PO".b ])
    RpmsRpc.configure { |cfg| cfg.client = CapturedReplies::ReplayCiaClient.new(script) }
    assert_equal({ message: "TAKE WITH FOOD", special_handling: "PO" }, Medication.drug_message(1))
  end

  # Nothing is sent for an argument that cannot be one.
  def test_nothing_is_sent_for_an_argument_that_is_not_one
    @client = CapturedReplies::ReplayCiaClient.new({})
    RpmsRpc.configure { |cfg| cfg.client = @client }
    assert_nil Order.action_validity(99_902, 4, :sign_off, 206)
    assert_nil Order.action_validity(99_902, "4;x", :discontinue, 206)
    assert_nil Order.action_validity("0", 4, :discontinue, 206)
    assert_nil Order.signature_required?(99_902, "4^1")
    assert_nil Medication.drug_message("1^2")
    assert_empty @client.calls
  end
end
