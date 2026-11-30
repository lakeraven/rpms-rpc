# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/medication"
require "rpms_rpc/api/order"
require_relative "../captured_replies"

# The checks VueCentric's medication dialog makes while a provider writes a
# prescription, on the replies the demo image sent as the provider
# (test/fixtures/captured_replies/medication-dialog-checks.yml, recorded as
# flows), replayed through CiaClient's own reads. The round trip is
# test/live/medication_dialog_checks_live_test.rb.
class MedicationDialogChecksTest < Minitest::Test
  SLUG = "medication-dialog-checks"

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

  def test_schedules_and_quantities
    assert replay("schedule_inpatient") { RpmsRpc::Medication.valid_schedule?("Q2H") }
    refute replay("schedule_not_on_file") { RpmsRpc::Medication.valid_schedule?("NOT A SCHEDULE") }
    assert replay("schedule_outpatient") { RpmsRpc::Medication.valid_schedule?("DAILY", setting: :outpatient) }
    assert replay("quantity") { RpmsRpc::Medication.valid_quantity?(90) }
    refute replay("quantity_not_a_number") { RpmsRpc::Medication.valid_quantity?("ABC") }
  end

  def test_who_may_prescribe
    assert_equal({ authorized: true, reason: nil }, replay("authorized") { RpmsRpc::Medication.prescriber_authorization(206) })
    assert_equal({ authorized: false, reason: "TEST USER is not authorized to write medication orders." },
                 replay("not_authorized") { RpmsRpc::Medication.prescriber_authorization(2) })
    refute replay("dea_check") { RpmsRpc::Medication.dea_check_fails?(1521, 206) }
  end

  def test_refills_and_an_active_item
    assert_equal 3, replay("max_refills_90_days") { RpmsRpc::Medication.max_refills(99_902, drug_ien: 32, days_supply: 90, orderable_ien: 1521) }
    assert_nil replay("orderable_active") { RpmsRpc::Order.orderable_inactive_message(1521) }
  end

  # Nothing is sent for an argument that cannot be one.
  def test_an_argument_that_is_not_one_sends_nothing
    @client = CapturedReplies::ReplayCiaClient.new({})
    RpmsRpc.configure { |cfg| cfg.client = @client }

    refute RpmsRpc::Medication.valid_schedule?(" ")
    refute RpmsRpc::Medication.valid_quantity?("")
    assert_nil RpmsRpc::Medication.prescriber_authorization("x")
    refute RpmsRpc::Medication.dea_check_fails?(0, 206)
    assert_nil RpmsRpc::Medication.max_refills(99_902, drug_ien: 32, days_supply: 0, orderable_ien: 1521)
    assert_nil RpmsRpc::Order.orderable_inactive_message(nil)
    assert_raises(ArgumentError) { RpmsRpc::Medication.valid_schedule?("Q2H", setting: :home) }
    assert_empty @client.calls
  end
end
