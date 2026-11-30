# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/refill_request"
require_relative "../captured_replies"

# The e-prescribing refill queue reads, on the replies the demo image sent as
# the provider for one synthetic renewal request filed through DDR FILER
# (test/fixtures/captured_replies/refill-requests.yml, recorded as flows),
# replayed through CiaClient's own reads. The round trip is
# test/live/refill_request_live_test.rb. rpms-rpc#959.
class RefillRequestTest < Minitest::Test
  SLUG = "refill-requests"
  REFILL = RpmsRpc::RefillRequest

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

  def test_the_queue_reads_each_piece_of_the_request
    rows = replay("queue") { REFILL.queue }
    assert_equal 1, rows.size
    row = rows.first

    assert_equal 1, row[:ien]
    assert_equal "DEMO959RR1", row[:message_id]
    assert_equal({ code: 5, name: "TO BE MAPPED" }, row[:status])
    assert_equal :renewal, row[:request_type]
    assert_nil row[:change_type]
    assert_equal Time.new(2026, 11, 29, 21, 0, 15), row[:received_at]
    assert_equal({ dfn: 990_001, name: "ALPHA,CASEY" }, row[:patient])
    assert_equal "ALPHA,CASEY", row[:patient_name]
    assert_equal Date.new(1952, 5, 26), row[:patient_birth_date]
    assert_equal "FEMALE", row[:patient_sex]
    assert_nil row[:patient_phone], "the message's patient phone: no HL7 MESSAGE is filed"
    assert_equal({ duz: 206, name: "PROFILE,MD" }, row[:provider])
    assert_equal({ ien: 10, name: "DEMO PRIMARY CARE" }, row[:location])
    assert_equal({ ien: 1, name: "DEMO PHARMACY", phone: "(406)555-0100", fax: "(406)555-0101", address: "1 DEMO WAY ANYWHERE ,MT 59000" },
                 row[:pharmacy])
    assert_equal({ orderable_item_ien: 1521, name: nil }, row[:medication], "the drug the message names: none filed")
    assert_equal "TAKE ONE TABLET BY MOUTH EVERY DAY", row[:sig]
    assert_equal "D:30 QTY:30 RF:2 DAW:NO Indication: ", row[:order_summary]
    assert_nil row[:patient_instructions]
    assert_equal "DMP", row[:items_matched]
    assert_equal [ "Failed to map Order Number", "[MAP OR DENY]" ], row[:match_notes]
    assert_nil row[:denied]
    assert_nil row[:order_ien]
    assert_nil row[:prescription]
  end

  def test_the_queue_by_message_date_and_an_empty_status
    rows = replay("queue_by_date") { REFILL.queue(types: %i[renewal change], from: Date.new(2026, 11, 28), to: Date.new(2026, 11, 29)) }
    assert_equal [ 1 ], rows.map { |r| r[:ien] }
    assert_equal [], replay("queue_denied") { REFILL.queue(statuses: [ 3 ]) }, "no denied request: an empty reply"
  end

  def test_the_status_and_none_for_a_request_not_on_file
    assert_equal({ code: 5, name: "TO BE MAPPED" }, replay("status") { REFILL.status(1) })
    assert_nil replay("status_not_on_file") { REFILL.status(999_999) }
  end

  def test_the_mapping_as_filed_and_none_for_a_request_not_on_file
    mapping = replay("mapping") { REFILL.mapping(1) }
    assert_equal({ orderable_item: { ien: 1521, name: "ASPIRIN TAB,SA " }, quantity: 30, days_supply: 30, requested_drug: nil,
                   instructions: [ "30 TABLET" ], sig: [ "TAKE ONE TABLET BY MOUTH EVERY DAY" ] }, mapping)
    assert_nil replay("mapping_not_on_file") { REFILL.mapping(999_999) }, "GETREC is not sent"
  end

  def test_the_detail_text_and_none_for_a_request_not_on_file
    text = replay("detail") { REFILL.detail(1) }
    lines = text.split("\n", -1)
    assert_equal "-" * 79, lines.first
    assert_includes lines, "   MAPPED DATA:"
    assert_includes lines, "       Patient: ALPHA,CASEY"
    assert_includes lines, "      Pharmacy: DEMO PHARMACY Ph: (406)555-0100"
    assert_includes lines, "", "blank lines are kept"
    assert_nil replay("detail_not_on_file") { REFILL.detail(999_999) }, "DETAIL is not sent"
  end

  def test_the_count_and_whether_the_patient_has_a_request
    assert_equal({ count: 1, patient_has_request: true }, replay("queue_count") { REFILL.queue_count(990_001) })
    assert_equal({ count: 1, patient_has_request: false }, replay("queue_count_other_patient") { REFILL.queue_count(990_002) })
  end

  # An RPC that fails raises the client's typed error, never an empty queue:
  # the M error the broker answered GETLIST with (captured with no arguments,
  # getlist_without_arguments), replayed as the reply to each read.
  def test_a_failed_call_raises_a_typed_error_not_an_empty_queue
    error = CapturedReplies.raw(SLUG, "getlist_without_arguments")
    rpcs = [ "APSPESG GETLIST", "APSPES2 RREQSTAT", "APSPESG QUEVWCNT" ]
    @client = CapturedReplies::ReplayCiaClient.new(rpcs.to_h { |rpc| [ rpc, [ error ] * 3 ] })
    RpmsRpc.configure { |cfg| cfg.client = @client }

    assert_raises(RpmsRpc::Client::RpcMError) { REFILL.queue }
    assert_raises(RpmsRpc::Client::RpcMError) { REFILL.status(1) }
    assert_raises(RpmsRpc::Client::RpcMError) { REFILL.mapping(1) }
    assert_raises(RpmsRpc::Client::RpcMError) { REFILL.detail(1) }
    assert_raises(RpmsRpc::Client::RpcMError) { REFILL.queue_count(990_001) }
  end

  # A reply that does not read the way the routine writes it raises
  # Client::RpcError: a queue row that is not IEN^..., a status that is not a
  # code, a count that is not COUNT^FLAG. Each is the captured reply with its
  # first piece changed, so the frame stays the broker's.
  def test_a_reply_that_is_not_the_routines_raises
    queue = CapturedReplies.raw(SLUG, "queue/1").sub("\x001^".b, "\x00X^".b)
    status = CapturedReplies.raw(SLUG, "status/1").sub("\x005".b, "\x00Y".b)
    count = CapturedReplies.raw(SLUG, "queue_count/1").sub("\x001^1".b, "\x001".b)
    @client = CapturedReplies::ReplayCiaClient.new("APSPESG GETLIST" => [ queue ], "APSPES2 RREQSTAT" => [ status ],
                                                   "APSPESG QUEVWCNT" => [ count ])
    RpmsRpc.configure { |cfg| cfg.client = @client }

    assert_raises(RpmsRpc::Client::RpcError) { REFILL.queue }
    assert_raises(RpmsRpc::Client::RpcError) { REFILL.status(1) }
    assert_raises(RpmsRpc::Client::RpcError) { REFILL.queue_count(990_001) }
  end

  # Nothing is sent for an argument that cannot be one.
  def test_an_argument_that_is_not_one_sends_nothing
    @client = CapturedReplies::ReplayCiaClient.new({})
    RpmsRpc.configure { |cfg| cfg.client = @client }

    assert_nil REFILL.status(0)
    assert_nil REFILL.mapping("x")
    assert_nil REFILL.detail(nil)
    assert_raises(ArgumentError) { REFILL.queue_count(0) }
    assert_raises(ArgumentError) { REFILL.queue(statuses: [ 7 ]) }
    assert_raises(ArgumentError) { REFILL.queue(statuses: []) }
    assert_raises(ArgumentError) { REFILL.queue(types: [ :refill ]) }
    assert_raises(ArgumentError) { REFILL.queue(from: "T-7") }
    assert_empty @client.calls
  end
end
