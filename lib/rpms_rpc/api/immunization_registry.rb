# frozen_string_literal: true

require_relative "immunization"

module RpmsRpc
  # The immunization component's reads beside a patient's history (BGOVIMM,
  # under the CIAV VUECENTRIC sign-on option): the contraindications it
  # offers, whether the state forecaster is on, what it forecasts and when it
  # last ran for a patient, whether a vaccine may be given twice on one day,
  # and the patient's immunization registry entry. Reads only.
  module Immunization
    # Each RPC's mapping (lib/rpms_rpc/mappings/ihs.rb) binds CIAV
    # VUECENTRIC, the one option the build lists them in (ADR 0011).
    # $$ERR^BGOUTL(1083): the patient has no IMMUNIZATION PATIENT (#9002084) entry.
    NOT_REGISTERED = "-1083"
    NO_STATE_DATA = "No state data found"

    # GETCONT^BGOVIMM2: the active CONTRAINDICATION REASONS (#9002084.81)
    # the component offers, as { ien:, name: }.
    def contraindications
      bgovimm_lines(:immunization_contraindications, "").filter_map do |line|
        ien, name = line.split("^", 2)
        { ien: ien.to_i, name: name.to_s } if ien.to_i.positive?
      end
    end
    shape :contraindications, resource: "immunizations", verb: "GET", path: "/immunizations/contraindications"

    # FOREON^BGOVIMM5: false when a BGO IMM REGISTRY ON parameter turns the
    # state forecaster off, true otherwise.
    def state_forecaster_on?
      bgovimm_lines(:immunization_state_forecaster_on).first.to_s.strip == "1"
    end
    shape :state_forecaster_on?, resource: "immunizations", verb: "GET", path: "/immunizations/state-forecaster-on"

    # The state registry made no forecast for the patient, and the package said
    # why: +package_message+ is its text, as FORECAST^BGOVIMM4 answers it.
    # "State forecaster is turned off" when BGO IMM REGISTRY ON turns it off
    # (state_forecaster_on? says so first); otherwise the outside service's
    # answer for the state: RESPONSE^BYIMAPI's "No Query Response: <patient>"
    # when the registry never answered a query for the patient, or the
    # registry's own error lines, each with " for <state>" after it.
    class StateForecastError < RpmsRpc::Client::RpcError
      attr_reader :state, :package_message

      def initialize(rpc, state, package_message)
        @state = state
        @package_message = package_message
        super("#{rpc}: #{package_message}")
      end
    end

    # FORECAST^BGOVIMM4 pads each due vaccine's name to 12 and its status to 8,
    # one of these (the routine's own words for the registry's due codes).
    STATE_FORECAST_STATUSES = %w[Due Overdue Future Complete].freeze
    STATE_FORECAST_ROW = /\A(.*\S)\s+(#{STATE_FORECAST_STATUSES.join('|')})\s*\z/
    STATE = /\A[A-Za-z][A-Za-z .]{1,29}\z/

    # FORECAST^BGOVIMM4: what the state immunization registry forecasts for the
    # patient, from its last answer to the site's query (^BYIMRT), as
    # [{ vaccine:, status: }], status the routine's word ("Due"). state is the
    # state's postal abbreviation ("WA") or its STATE (#5) name. The routine
    # lists only the vaccines the registry says are due (patch 28), so [] is
    # none listed. When the package made no forecast it answers its reason
    # instead, and this raises StateForecastError with that text; a reason is
    # never returned as a vaccine or as none due, even beside due lines. nil
    # for a DFN that is not a positive integer or a state that is not a name,
    # sent nowhere.
    def state_forecast(dfn, state:)
      return nil unless positive_id?(dfn) && state.to_s.match?(STATE)

      mapping = DataMapper[:immunization_state_forecast]
      rows = bgovimm_lines(:immunization_state_forecast, dfn.to_s, state.to_s).map(&:strip).reject(&:empty?)
      reasons = rows.grep_v(STATE_FORECAST_ROW)
      raise StateForecastError.new(mapping.rpc_name, state.to_s, reasons.join(" ")) unless reasons.empty?

      rows.map { |row| row.match(STATE_FORECAST_ROW).then { |md| { vaccine: md[1], status: md[2] } } }
    end
    shape :state_forecast, resource: "immunizations", verb: "GET", path: "/patients/{dfn}/immunizations/state-forecast"

    # DTERUN^BGOVIMM5: the date the state forecaster last answered for the
    # patient, as the external text the routine sends, or nil when it never
    # has ("No state data found").
    def state_forecast_last_run(dfn)
      text = bgovimm_lines(:immunization_state_forecast_run, dfn.to_s).first.to_s.strip
      text.empty? || text == NO_STATE_DATA ? nil : text
    end
    shape :state_forecast_last_run, resource: "immunizations", verb: "GET", path: "/patients/{dfn}/immunizations/state-forecast-last-run"

    # DUPALLOW^BGOVIMM6: whether the vaccine (#9999999.14 IEN) may be given
    # twice on one day: true when IMMUNIZATION DUPLICATE ALLOWED (#9002084.97)
    # lists it.
    def duplicates_allowed?(vaccine_ien)
      bgovimm_lines(:immunization_duplicates_allowed, vaccine_ien.to_s).first.to_s.strip == "1"
    end
    shape :duplicates_allowed?, resource: "immunizations", verb: "GET", path: "/immunizations/vaccines/{vaccine_ien}/duplicates-allowed"

    # GETCASE^BGOVIMM2: the patient's IMMUNIZATION PATIENT (#9002084) entry as
    # the GETS^DIQ lines the routine answers, or nil when the patient is not
    # registered in the immunization package. Another package error raises.
    def registry_case(dfn)
      lines = bgovimm_lines(:immunization_registry_case, dfn.to_s)
      first = lines.first.to_s
      return nil if first.start_with?("#{NOT_REGISTERED}^")
      raise RpmsRpc::Client::RpcError, "BGOVIMM GETCASE: #{first.split('^', 2).last}" if first.start_with?("-")

      lines
    end
    shape :registry_case, resource: "immunizations", verb: "GET", path: "/patients/{dfn}/immunizations/registry-case"

    private

    # The reply's lines, under the mapping's option. Read raw, not through
    # DataMapper#lines!, so a package error row (-1083^...) reaches the caller.
    def bgovimm_lines(mapping_name, *params)
      mapping = DataMapper[mapping_name]
      client = RpmsRpc.client
      lines = mapping.in_context(client) { client.call_rpc_lines(mapping.rpc_name, *params) }
      Array(lines).map { |line| line.to_s.delete("\x1E\x1F") }.reject(&:empty?)
    end
  end
end
