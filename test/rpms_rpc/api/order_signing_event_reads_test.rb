# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/order"
require_relative "../captured_replies"

# The order signing and event reads VueCentric makes, on the replies the demo
# image sent as the provider
# (test/fixtures/captured_replies/order-signing-event-reads.yml, recorded as
# flows), replayed through CiaClient's own reads. The round trip is
# test/live/order_signing_event_reads_live_test.rb.
class OrderSigningEventReadsTest < Minitest::Test
  SLUG = "order-signing-event-reads"
  Order = RpmsRpc::Order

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

  def test_the_dea_text_and_signing_information
    text = replay("dea_text") { Order.dea_text }
    assert_equal 2, text.size
    assert_match(/\ABy completing the two-factor authentication protocol/, text.first)

    info = replay("dea_signing_info") { Order.dea_signing_info(99_902, 206) }
    assert_equal [ "DEMO,PATIENT TWO", "PROFILE,MD", "AP1234563", nil ], info.values_at(:patient, :provider, :dea, :dea_x)
    assert_equal Date.new(2026, 11, 30), info[:issued_on]
    assert_equal [ "123 ELM STREET", "ANYWHERE, ILLINOIS  99999" ], info[:address]
  end

  def test_find_reads_one_of_the_patients_orders
    order = replay("find") { Order.find(99_902, 4) }
    assert_equal [ "4;2", 6, 206, "DEMO IHS CLINIC", 3 ], order.values_at(:order_id, :status_ien, :provider_duz, :location, :location_ien)
    assert_equal "*ASPIRIN TAB,SA  800MG", order[:text].first
    refute_equal "", order[:text].last, "trailing blank text lines are dropped"

    first = replay("find_action") { Order.find(99_902, "4;1") }
    assert_equal [ "4;1", 12 ], first.values_at(:order_id, :status_ien)

    assert_nil replay("find_other_patient") { Order.find(4, 4) }
    assert_equal [ "ORWORR AGET" ], CapturedReplies.flow_calls(SLUG, "find_other_patient").map(&:first)
  end

  def test_an_orders_patient_event_and_the_event
    assert_equal 1, replay("patient_event_ien") { Order.patient_event_ien(4, 2) }
    assert_nil replay("patient_event_ien_other_patient") { Order.patient_event_ien(99_902, 2) }
    assert_equal [ "ORWORR AGET" ], CapturedReplies.flow_calls(SLUG, "patient_event_ien_other_patient").map(&:first)

    assert_equal({ type: :discharge, event_ien: 1, name: "LKR DEMO DISCHARGE", display_name: "Demo Discharge", dialog_ien: nil },
                 replay("event") { Order.event(4, 1) })
    assert_nil replay("event_other_patient") { Order.event(99_902, 1) }
    assert_equal [ "OREVNTX PAT" ], CapturedReplies.flow_calls(SLUG, "event_other_patient").map(&:first)
  end

  # A reply that is not the routine's raises rather than reading as an
  # answer: each flow's own replies, with the read's reply replaced.
  def test_a_reply_that_is_not_the_routines_raises
    {
      [ "dea_signing_info", "ORDEA SIGINFO", "5\x00DEMO,PATIENT TWO\rProvider: PROFILE,MD\r" ] => -> { Order.dea_signing_info(99_902, 206) },
      [ "find", "ORWORR GETBYIFN", "5\x00ASPIRIN\r" ] => -> { Order.find(99_902, 4) },
      [ "patient_event_ien", "OREVNTX1 ODPTEVID", "5\x00-1" ] => -> { Order.patient_event_ien(4, 2) },
      [ "event", "OREVNTX1 GTEVT", "5\x00X^1^LKR DEMO DISCHARGE^Demo Discharge^" ] => -> { Order.event(4, 1) }
    }.each do |(flow, rpc, reply), read|
      script = CapturedReplies.flow_script(SLUG, flow).merge(rpc => [ reply.b ])
      RpmsRpc.configure { |cfg| cfg.client = CapturedReplies::ReplayCiaClient.new(script) }
      assert_raises(RpmsRpc::Client::RpcError, "#{rpc} answered #{reply.inspect}") { read.call }
    end
  end

  # Nothing is sent for an argument that cannot be one.
  def test_an_argument_that_is_not_one_sends_nothing
    @client = CapturedReplies::ReplayCiaClient.new({})
    RpmsRpc.configure { |cfg| cfg.client = @client }

    assert_nil Order.dea_signing_info(0, 206)
    assert_nil Order.dea_signing_info(99_902, "206x")
    assert_nil Order.find(99_902, "4;")
    assert_nil Order.patient_event_ien(4, "2.5")
    assert_nil Order.event("", 1)
    assert_empty @client.calls
  end
end
