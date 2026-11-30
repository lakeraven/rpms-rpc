# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/orwu"
require "rpms_rpc/api/encounter"
require "rpms_rpc/api/e_signature"
require "rpms_rpc/api/order"
require_relative "../captured_replies"

# The date, name and site reads VueCentric makes around a chart and an order,
# on the replies the demo image sent as the provider
# (test/fixtures/captured_replies/session-site-reads.yml, recorded as flows),
# replayed through CiaClient's own reads. The round trip is
# test/live/session_site_reads_live_test.rb.
class SessionSiteReadsTest < Minitest::Test
  SLUG = "session-site-reads"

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

  def test_date_expressions_as_fileman_and_none_for_a_rejected_one
    assert_equal "3261130", replay("dialog_today") { RpmsRpc::Orwu.dialog_datetime("T") }
    assert_equal "3261201.08", replay("dialog_tomorrow_at_eight") { RpmsRpc::Orwu.dialog_datetime("T+1@08:00") }
    assert_nil replay("dialog_rejected") { RpmsRpc::Orwu.dialog_datetime("FOO") }
    assert_equal "3261123", replay("valid_week_ago") { RpmsRpc::Orwu.valid_datetime("T-7") }
    assert_nil replay("valid_rejected") { RpmsRpc::Orwu.valid_datetime("FOO") }
  end

  def test_an_entrys_name_and_none_for_an_entry_not_on_file
    assert_equal "PROFILE,MD", replay("external_name") { RpmsRpc::Orwu.external_name(206, 200) }
    assert_nil replay("external_name_missing") { RpmsRpc::Orwu.external_name(999_999, 200) }
  end

  def test_the_session_and_site_settings
    refute replay("anytime_encounters") { RpmsRpc::Encounter.anytime_encounters? }, "an unset parameter reads as false"
    refute replay("pki_user") { RpmsRpc::ESignature.pki_user? }
    assert replay("pki_site") { RpmsRpc::ESignature.pki_site? }
    refute replay("pfss_active") { RpmsRpc::Order.pfss_active? }
  end

  # Nothing is sent for an argument that cannot be one.
  def test_an_argument_that_is_not_one_sends_nothing
    @client = CapturedReplies::ReplayCiaClient.new({})
    RpmsRpc.configure { |cfg| cfg.client = @client }

    assert_raises(ArgumentError) { RpmsRpc::Orwu.dialog_datetime(" ") }
    assert_raises(ArgumentError) { RpmsRpc::Orwu.valid_datetime("") }
    assert_nil RpmsRpc::Orwu.external_name(0, 200)
    assert_nil RpmsRpc::Orwu.external_name(206, "VA(200,")
    refute RpmsRpc::ESignature.pki_user?("x")
    assert_empty @client.calls
  end
end
