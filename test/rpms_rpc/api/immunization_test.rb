# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/immunization"
require_relative "../captured_replies"

# Immunization.text_summary reads the BGOVIMM PROFILE replies a fresh rpms-ydb
# container sent (test/fixtures/captured_replies/bgovimm-profile.yml),
# replayed through CiaClient. rpms-rpc#656: the read is the patient's
# Immunization Profile, keyed by DFN, and a package error is never a summary.
# test/live/immunization_profile_live_test.rb proves the call live.
class ImmunizationTest < Minitest::Test
  SLUG = "bgovimm-profile"
  RPC = "BGOVIMM PROFILE"
  NOT_IN_REGISTER = [
    "This patient is not in the Immunization Register.",
    "The Immserve Profile cannot be stored and displayed",
    "if the patient is not in the Register."
  ].join("\n").freeze

  def teardown
    RpmsRpc.reset!
  end

  def replay(name)
    client = CapturedReplies::ReplayCiaClient.new(RPC => [ CapturedReplies.raw(SLUG, name) ])
    RpmsRpc.configure { |cfg| cfg.client = client }
    client
  end

  def sent(name) = CapturedReplies.file(SLUG).fetch("captures").find { |c| c["name"] == name }.fetch("inputs")

  def test_a_patient_not_in_the_register_reads_the_packages_message
    client = replay("not_in_register")

    assert_equal NOT_IN_REGISTER, RpmsRpc::Immunization.text_summary("4")
    assert_equal [ { rpc: RPC, params: sent("not_in_register") } ], client.calls,
                 "text_summary sends the patient's DFN to BGOVIMM PROFILE, nothing else"
  end

  def test_a_package_error_raises_and_is_never_a_summary
    replay("registered_no_profile")

    error = assert_raises(RpmsRpc::Client::RpcError) { RpmsRpc::Immunization.text_summary("2") }
    assert_includes error.message, "Imm/Serve Patient Profile not provided"
    assert_includes error.message, "#307"
  end

  def test_an_invalid_dfn_reaches_no_wire
    client = replay("not_in_register")

    [ nil, "", "0", "-1" ].each { |dfn| assert_nil RpmsRpc::Immunization.text_summary(dfn) }
    assert_empty client.calls
  end
  # BGOVIMM GET with "F" (test/fixtures/captured_replies/bgovimm-forecast.yml):
  # the demo build's forecasting is off, and the package says so in the one
  # "F" row. Immunization.forecast raises it, never a vaccine or none due.
  def test_a_forecast_the_package_did_not_produce_raises_its_reason
    %w[forecasting_disabled forecasting_disabled_other_patient].each do |name|
      client = CapturedReplies::ReplayCiaClient.new("BGOVIMM GET" => [ CapturedReplies.raw("bgovimm-forecast", name) ])
      RpmsRpc.configure { |cfg| cfg.client = client }
      inputs = CapturedReplies.file("bgovimm-forecast").fetch("captures").find { |c| c["name"] == name }.fetch("inputs")

      error = assert_raises(RpmsRpc::Immunization::ForecastError) { RpmsRpc::Immunization.forecast(inputs.first.split("^").first) }
      assert_equal 314, error.code
      assert_equal "Immunization Forecasting disabled (see Site Parameters).", error.package_message
      assert_kind_of RpmsRpc::Client::RpcError, error, "a host rescuing RpcError still sees it"
      assert_equal [ { rpc: "BGOVIMM GET", params: inputs } ], client.calls.reject { |c| c[:rpc] == :create_context }
    end
  end

  def test_an_invalid_dfn_sends_no_forecast_read
    client = CapturedReplies::ReplayCiaClient.new({})
    RpmsRpc.configure { |cfg| cfg.client = client }

    [ nil, "", "0", "-1" ].each { |dfn| assert_nil RpmsRpc::Immunization.forecast(dfn) }
    assert_empty client.calls
  end

  # Immunization.find reads the patient's own history (BGOVIMM GET) and
  # picks the dose from it (test/fixtures/captured_replies/immunization-find.yml:
  # the demo build files V IMMUNIZATIONs 1 and 2 for DFN 4). It once asked
  # FileMan whose dose an IEN was and read that patient's history, so it
  # answered any patient's dose (rpms-rpc#919).
  FIND = "immunization-find"

  def replay_find(flow)
    client = CapturedReplies::ReplayCiaClient.new(CapturedReplies.flow_script(FIND, flow))
    RpmsRpc.configure { |cfg| cfg.client = client }
    client
  end

  def find_calls(client) = client.calls.reject { |c| c[:rpc] == :create_context }.map { |c| [ c[:rpc], c[:params] ] }

  def test_find_picks_the_dose_from_the_patients_own_history
    client = replay_find("find_own")

    dose = RpmsRpc::Immunization.find(4, 1)

    assert_equal "1", dose[:ien]
    assert_equal "Influenza, adjuvanted, trivalent, injectable, preservative free", dose[:vaccine_display]
    assert_equal [ [ "BGOVIMM GET", [ "4^I" ] ] ], find_calls(client)
    assert_equal CapturedReplies.flow_calls(FIND, "find_own"), find_calls(client)
  end

  def test_find_does_not_answer_another_patients_dose
    client = replay_find("find_another_patients")

    assert_nil RpmsRpc::Immunization.find(99_902, 1)
    assert_equal [ [ "BGOVIMM GET", [ "99902^I" ] ] ], find_calls(client), "only the asking patient's history is read"
  end

  def test_find_without_a_patient_and_an_ien_sends_nothing
    client = CapturedReplies::ReplayCiaClient.new({})
    RpmsRpc.configure { |cfg| cfg.client = client }

    [ [ 4, nil ], [ 4, 0 ], [ nil, 1 ], [ "0", 1 ], [ "4^F", 1 ], [ 4, "1x" ] ].each do |dfn, ien|
      assert_nil RpmsRpc::Immunization.find(dfn, ien), "find(#{dfn.inspect}, #{ien.inspect})"
    end
    assert_empty client.calls
  end
end
