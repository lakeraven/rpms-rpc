# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/immunization_registry"
require_relative "../captured_replies"

# Immunization.record and Immunization.state_forecast on the replies the demo
# image sent (test/fixtures/captured_replies/bgovimm-set.yml, recorded as the
# medical assistant, and bgovimm4-forecast.yml, as the provider), replayed
# through CiaClient. Each replay asserts the calls the method sends are the
# ones recorded. The round trips are test/live/immunization_record_live_test.rb
# and immunization_state_forecast_live_test.rb. rpms-rpc#962.
class ImmunizationRecordTest < Minitest::Test
  I = RpmsRpc::Immunization
  SET = "bgovimm-set"
  FORECAST = "bgovimm4-forecast"
  MA_DUZ = 204 # PROFILE,MA, who the capture signed on as
  ARGS = { dfn: 99_902, visit_ien: 123, vaccine_ien: 243, lot: 1, site: "LDI", volume: "0.5" }.freeze

  def teardown
    RpmsRpc.reset!
  end

  def replay(slug, flow)
    @client = CapturedReplies::ReplayCiaClient.new(CapturedReplies.flow_script(slug, flow)).signed_on_as(MA_DUZ)
    RpmsRpc.configure { |cfg| cfg.client = @client }
    @expected = CapturedReplies.flow_calls(slug, flow)
  end

  def sent = @client.calls.reject { |c| c[:rpc] == :create_context }.map { |c| [ c[:rpc], c[:params] ] }

  def test_a_recorded_dose_answers_its_v_immunization_ien
    replay(SET, "record")

    assert_equal({ success: true, ien: 3, raw: "3", error: nil, message: nil }, I.record(**ARGS))
    assert_equal @expected, sent, "the site and volume are checked, then their internal values sent, the signed-on user as provider"
  end

  def test_the_same_vaccine_again_that_day_is_the_packages_refusal
    replay(SET, "record_same_day")

    result = I.record(**ARGS)
    refute result[:success]
    assert_equal :refused, result[:error]
    assert_equal "The immunization package has reported an error: An Immunization for this vaccine on this date " \
                 "is already recorded. #423", result[:message]
    assert_equal @expected, sent
  end

  def test_a_visit_that_does_not_exist_is_refused
    replay(SET, "record_no_visit")

    result = I.record(**ARGS, visit_ien: 999_999_999)
    assert_equal({ success: false, ien: nil, raw: "-1003^Visit does not exist.", error: :refused,
                   message: "Visit does not exist." }, result)
    assert_equal @expected, sent
  end

  def test_a_site_or_volume_the_field_refuses_sends_no_bgovimm_set
    { "record_invalid_site" => [ { site: "LEFT ARM" }, :invalid_site, "INJECTION SITE" ],
      "record_invalid_volume" => [ { volume: "abc" }, :invalid_volume, "VOLUME" ] }.each do |flow, (change, error, field)|
      replay(SET, flow)

      result = I.record(**ARGS, **change)
      assert_equal error, result[:error], flow
      assert_includes result[:message], "for field #{field} in file V IMMUNIZATION is not valid", flow
      refute_includes @client.rpcs_called, "BGOVIMM SET", flow
      assert_equal @expected, sent, flow
    end
  end

  def test_the_dose_reads_back_on_the_patients_history
    replay(SET, "for_patient")

    dose = I.for_patient(99_902).find { |row| row[:ien] == "3" }
    assert_equal({ ien: "3", vaccine_display: "Influenza, split virus, trivalent, injectable, preservative",
                   lot_number: "CAPTURE-962", site: "Left Deltoid IM", dose_quantity: 0.5, performer_duz: "204",
                   performer_name: "PROFILE,MA" }, dose.except(:occurrence_datetime, :manufacturer))
  end

  def test_an_id_that_is_not_a_positive_integer_sends_nothing
    replay(SET, "record")

    [ { dfn: 0 }, { visit_ien: "" }, { vaccine_ien: "abc" }, { lot: "LOT-1" }, { provider_duz: -1 } ].each do |change|
      assert_equal :invalid_id, I.record(**ARGS, **change)[:error], change.inspect
    end
    assert_empty sent
  end

  def test_a_state_forecast_not_made_raises_the_packages_reason
    { "no_response_wa" => [ 990_001, "WA", "No Query Response: ALPHA,CASEY for WASHINGTON" ],
      "no_response_ca" => [ 99_902, "CA", "No Query Response: DEMO,PATIENT TWO for CALIFORNIA" ],
      "turned_off" => [ 990_001, "WA", "State forecaster is turned off" ] }.each do |flow, (dfn, state, text)|
      replay(FORECAST, flow)

      error = assert_raises(I::StateForecastError, flow) { I.state_forecast(dfn, state: state) }
      assert_equal text, error.package_message
      assert_equal state, error.state
      assert_equal "BGOVIMM4 FORECAST: #{text}", error.message
      assert_kind_of RpmsRpc::Client::RpcError, error
      assert_equal @expected, sent, flow
    end
  end

  def test_a_state_forecast_for_no_patient_or_no_state_sends_nothing
    replay(FORECAST, "no_response_wa")

    [ [ 990_001, "" ], [ 990_001, "W" ], [ 990_001, "WA^1" ], [ 990_001, nil ], [ 0, "WA" ], [ nil, "WA" ] ].each do |dfn, state|
      assert_nil I.state_forecast(dfn, state: state), [ dfn, state ].inspect
    end
    assert_empty sent
  end
end
