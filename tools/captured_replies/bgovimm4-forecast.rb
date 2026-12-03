# frozen_string_literal: true

require "rpms_rpc/api/immunization_registry"

# Immunization.state_forecast, as it sends BGOVIMM4 FORECAST under CIAV
# VUECENTRIC, recorded as flows as the provider test role on the demo image.
# The demo's state forecaster is on (no BGO IMM REGISTRY ON parameter turns it
# off) and no state registry has ever answered a query for a demo patient, so
# FORECAST^BGOVIMM4 answers RESPONSE^BYIMAPI's reason for the state. Reads only.
# rpms-rpc#962.
FORECAST_I = RpmsRpc::Immunization

def forecast_reason(dfn, state)
  FORECAST_I.state_forecast(dfn, state: state)
  raise "expected Immunization::StateForecastError"
rescue FORECAST_I::StateForecastError
  nil
end

# BGO IMM REGISTRY ON's "F" instance for the system, set on a session of its
# own so the flow records only what the gem sends: "0" turns the forecaster
# off, "@" deletes the setting again. CIAVMRPC SETPAR is EN^XPAR, the stock
# call VueCentric's framework sets parameters with (CIAV VUECENTRIC).
def forecaster_switch(value)
  session = RpmsRpc::CiaClient.new(host: "127.0.0.1", port: Integer(ENV.fetch("BROKER_PORT", "9100")), timeout: 30)
  session.connect
  session.authenticate("PMD123", "PMD123!!")
  session.create_context("CIAV VUECENTRIC")
  answer = Array(session.call_rpc("CIAVMRPC SETPAR", "BGO IMM REGISTRY ON", value, "SYS", "F")).first.to_s
  raise "CIAVMRPC SETPAR #{value} answered #{answer.inspect}" unless answer == "0"
ensure
  session&.disconnect
end

CAPTURE = {
  rpc: "BGOVIMM4 FORECAST", entry_point: "FORECAST^BGOVIMM4",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!",
  note: "Each flow raises StateForecastError, which it rescues; the reply is kept. turned_off sets BGO IMM " \
        "REGISTRY ON (SYS, F) to 0 on a session of its own first and deletes it after.",
  flows: {
    "no_response_wa" => { about: "state_forecast(990001, state: \"WA\"): no registry answer for ALPHA,CASEY",
                          run: -> { forecast_reason(990_001, "WA") } },
    "no_response_ca" => { about: "state_forecast(99902, state: \"CA\"): no registry answer for DEMO,PATIENT TWO",
                          run: -> { forecast_reason(99_902, "CA") } },
    "turned_off" => { about: "state_forecast(990001, state: \"WA\") with BGO IMM REGISTRY ON turning the forecaster off",
                      run: lambda {
                        forecaster_switch("0")
                        begin
                          forecast_reason(990_001, "WA")
                        ensure
                          forecaster_switch("@")
                        end
                      } }
  }
}.freeze
