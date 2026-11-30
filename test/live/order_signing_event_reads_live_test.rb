# frozen_string_literal: true

require_relative "live_helper"
require_relative "wire_reads"
require "rpms_rpc/api/order"

# The order signing and event reads VueCentric makes, as the provider
# (rpms-rpc#957), each checked against the file it reads or another read of
# the same record:
#
# - Order.dea_text (ORDEA DEATEXT): the OR DEA TEXT parameter's lines.
# - Order.dea_signing_info (ORDEA SIGINFO): the patient's NAME (#2 .01), the
#   provider's NAME and DEA# (#200 .01, 53.2), and the server's today.
# - Order.find (ORWORR GETBYIFN): the same order and action Order.summaries (ORWORR
#   GET4LST) reads, and nil for another patient's order.
# - Order.patient_event_ien (OREVNTX1 ODPTEVID): an event on the patient's
#   delayed-event list, and nil for another patient's order.
# - Order.event (OREVNTX1 GTEVT): the OE/RR RELEASE EVENT's NAME and TYPE OF
#   EVENT (#100.5 .01, 2), and nil for another patient's event.
#
# Reads only.
class OrderSigningEventReadsLiveTest < LiveSpec::Test
  include WireReads

  runs_as :provider

  DFN = 99_902 # DEMO,PATIENT TWO, with the seeded prescription
  ORDER = 4 # her seeded prescription
  EVENT_DFN = 4 # DEMO,PATIENT ONE, whose order 2 the seed delays until a demo discharge
  SEED_CHANGED = "the seed may have changed: is this the demo image?"

  def test_the_dea_text_is_the_sites_parameter
    text = RpmsRpc::Order.dea_text
    refute_empty text, "OR DEA TEXT is set on the demo image; #{SEED_CHANGED}"
    assert_includes text.join(" "), "DEA registration number"
  end

  def test_the_signing_information_names_the_patient_provider_and_dea_number
    info = RpmsRpc::Order.dea_signing_info(DFN)
    provider = entry("200", client.duz, ".01;53.2")
    assert_equal entry("2", DFN, ".01").dig(".01", :internal), info[:patient]
    assert_equal provider.dig(".01", :internal), info[:provider]
    assert_equal provider.dig("53.2", :internal), info[:dea]
    assert_equal RpmsRpc::FilemanDateParser.parse_date(fm_today.to_s), info[:issued_on]
    refute_empty info[:address]
  end

  def test_find_is_the_order_summaries_reads
    order = RpmsRpc::Order.find(DFN, ORDER)
    refute_nil order, SEED_CHANGED
    # The IEN alone reads the order's current action; GET4LST reads the action named.
    assert_equal RpmsRpc::Order.summaries(DFN, [ order[:order_id] ]).first, order
    assert_equal RpmsRpc::Order.summaries(DFN, [ "#{ORDER};1" ]).first, RpmsRpc::Order.find(DFN, "#{ORDER};1")
    other = listed("100", ".02").find { |o| o[:pieces][0] != "#{DFN};DPT(" } || flunk("an order of another patient; #{SEED_CHANGED}")
    assert_nil RpmsRpc::Order.find(DFN, other[:ien]), "order #{other[:ien]} is #{other[:pieces][0]}'s"
  end

  def test_an_orders_patient_event_and_the_event_are_the_patients
    events = RpmsRpc::Order.delayed_events(EVENT_DFN)
    refute_empty events, "DFN #{EVENT_DFN} has a delayed event; #{SEED_CHANGED}"
    delayed = listed("100", ".02").select { |o| o[:pieces][0] == "#{EVENT_DFN};DPT(" }
                                  .find { |o| RpmsRpc::Order.patient_event_ien(EVENT_DFN, o[:ien]) } || flunk("a delayed order; #{SEED_CHANGED}")
    ien = RpmsRpc::Order.patient_event_ien(EVENT_DFN, delayed[:ien])
    assert_includes events.map { |e| e[:event_ien] }, ien
    assert_nil RpmsRpc::Order.patient_event_ien(DFN, delayed[:ien]), "order #{delayed[:ien]} is DFN #{EVENT_DFN}'s"

    event = RpmsRpc::Order.event(EVENT_DFN, ien)
    filed = entry("100.5", event[:event_ien], ".01;2")
    assert_equal filed.dig(".01", :internal), event[:name]
    assert_equal RpmsRpc::Order::EVENT_TYPES.fetch(filed.dig("2", :internal)), event[:type]
    assert_nil RpmsRpc::Order.event(DFN, ien), "patient event #{ien} is DFN #{EVENT_DFN}'s"
  end
end
