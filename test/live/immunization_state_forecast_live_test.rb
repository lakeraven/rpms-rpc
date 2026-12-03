# frozen_string_literal: true

require_relative "live_helper"
require "rpms_rpc/api/immunization_registry"

# Immunization.state_forecast reads what the state immunization registry
# forecasts for a patient through BGOVIMM4 FORECAST (FORECAST^BGOVIMM4), in
# CIAV VUECENTRIC. The forecast is the outside service's: FORECAST^BGOVIMM4
# reads the registry's last answer to the site's query (RESPONSE^BYIMAPI,
# ^BYIMRT). When the package made no forecast it answers its reason, which
# must reach the host as StateForecastError with the package's text, never as
# an empty forecast.
#
# On the demo image the forecaster is on (no BGO IMM REGISTRY ON parameter
# turns it off) and no registry has ever answered for a demo patient, so the
# reason is "No Query Response: <patient> for <state>". Reads only.
class ImmunizationStateForecastLiveTest < LiveSpec::Test
  runs_as :provider, :medical_assistant

  I = RpmsRpc::Immunization
  PATIENTS = { 990_001 => "ALPHA,CASEY", 99_902 => "DEMO,PATIENT TWO" }.freeze
  STATES = { "WA" => "WASHINGTON", "CA" => "CALIFORNIA" }.freeze

  def test_a_state_that_never_answered_raises_the_packages_reason
    assert I.state_forecaster_on?, "the demo image's state forecaster is on; this spec reads its answer when nothing came back"
    PATIENTS.each do |dfn, name|
      assert_nil I.state_forecast_last_run(dfn), "a registry answered for DFN #{dfn}: this spec expects none on the demo image"
      STATES.each do |state, state_name|
        error = assert_raises(I::StateForecastError, "DFN #{dfn} #{state}: an empty or partial forecast instead of the reason") do
          I.state_forecast(dfn, state: state)
        end
        assert_equal "No Query Response: #{name} for #{state_name}", error.package_message
        assert_equal state, error.state
      end
      puts "\n#{role}: DFN #{dfn} -> #{STATES.keys.join(', ')}: no registry answer, raised with the package's reason"
    end
  end
end

# The other reason: a site that turns the state forecaster off. The demo image
# does not, so the spec turns it off for the system, BGO IMM REGISTRY ON's "F"
# instance set to 0, with CIAVMRPC SETPAR (EN^XPAR, the stock call
# VueCentric's framework sets parameters with, in CIAV VUECENTRIC), and
# deletes that setting afterwards. It WRITES a site parameter, so it runs only
# against a disposable local container.
class ImmunizationStateForecasterOffLiveTest < LiveSpec::Test
  runs_as :provider, :medical_assistant
  writes!

  I = RpmsRpc::Immunization

  def test_a_forecaster_the_site_turned_off_raises_the_packages_reason
    forecaster_switch("0")
    begin
      refute I.state_forecaster_on?, "BGO IMM REGISTRY ON (SYS, F) = 0 did not turn the forecaster off"
      error = assert_raises(I::StateForecastError, "an empty forecast instead of the reason") do
        I.state_forecast(990_001, state: "WA")
      end
      assert_equal "State forecaster is turned off", error.package_message
      puts "\n#{role}: forecaster off for the system -> raised: #{error.package_message}"
    ensure
      forecaster_switch("@")
    end
    assert I.state_forecaster_on?, "the forecaster is still off after the setting was deleted"
  end

  private

  def forecaster_switch(value)
    answer = RpmsRpc::ContextScope.scoped(client, "CIAV VUECENTRIC") do
      Array(client.call_rpc("CIAVMRPC SETPAR", "BGO IMM REGISTRY ON", value, "SYS", "F")).first.to_s
    end
    assert_equal "0", answer, "CIAVMRPC SETPAR #{value} answered #{answer.inspect}"
  end
end
