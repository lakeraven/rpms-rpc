# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/order"
require "rpms_rpc/api/medication"
require_relative "../captured_replies"

# The lookups VueCentric's order dialogs make as they open, on the replies the
# demo image sent as the provider
# (test/fixtures/captured_replies/order-dialog-lookups.yml, recorded as
# flows), replayed through CiaClient's own reads. The round trip is
# test/live/order_dialog_lookups_live_test.rb.
class OrderDialogLookupsTest < Minitest::Test
  SLUG = "order-dialog-lookups"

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

  def test_a_dialog_by_name_and_none_for_a_name_not_on_file
    assert_equal 129, replay("dialog_unit_dose") { RpmsRpc::Order.dialog_ien("PSJ OR PAT OE") }
    assert_nil replay("dialog_missing") { RpmsRpc::Order.dialog_ien("NO SUCH DIALOG") }
  end

  def test_a_dialog_that_is_no_iv_quick_order
    refute replay("iv_not_a_quick_order") { RpmsRpc::Order.iv_quick_order?(129) }
    refute replay("iv_missing") { RpmsRpc::Order.iv_quick_order?(999_999) }
  end

  def test_the_schedules_the_dialog_offers
    assert_equal [ { name: "Q2H", expansion: "EVERY 2 HOURS", type: "C" } ], replay("schedules") { RpmsRpc::Medication.schedules(99_902) }
  end

  # Nothing is sent for an argument that cannot be one.
  def test_an_argument_that_is_not_one_sends_nothing
    @client = CapturedReplies::ReplayCiaClient.new({})
    RpmsRpc.configure { |cfg| cfg.client = @client }

    assert_nil RpmsRpc::Order.dialog_ien(" ")
    assert_nil RpmsRpc::Order.dialog_ien("A^B")
    refute RpmsRpc::Order.iv_quick_order?("x")
    assert_empty RpmsRpc::Medication.schedules(0)
    assert_empty RpmsRpc::Medication.schedules(99_902, location_ien: "x")
    assert_empty @client.calls
  end
end
