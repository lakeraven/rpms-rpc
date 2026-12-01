# frozen_string_literal: true

require_relative "../shape"
require_relative "../mappings"

module RpmsRpc
  # Symbolic API for visit health-factor entry — IHS-specific structured
  # observations (tobacco use, food security, social risk, etc.) with an
  # optional severity level.
  # Underlying RPCs: BGOVHF GET (GET^BGOVHF — BGOVHF.m:8), BGOVHF SET
  # (SET^BGOVHF — BGOVHF.m:45).
  module HealthFactor
    extend self
    extend Shape::Declarable

    # The health factors recorded for a patient, as VueCentric's Health
    # Factors component lists them: BGOVHF GET (GET^BGOVHF), grouped by
    # factor, newest visit first.
    #
    #   for_patient(dfn, learn_only: false)
    #     => [{ category:, factor:, visit_date:, severity:, quantity:,
    #           visit_ien:, ien:, factor_ien:, comment:, visit_locked:,
    #           event_date:, start_date:, end_date: }, ...]
    #
    # ien is the V HEALTH FACTORS (#9000010.23) IEN; the dates are Dates.
    # learn_only: true keeps the learning-readiness factors only
    # ($$ISLEARN^BGOVHF). A -n^text reply raises Client::RpcError.
    def for_patient(dfn, learn_only: false)
      return [] if invalid_id?(dfn)

      DataMapper.patient_health_factors.fetch_many!("#{dfn}^#{learn_only ? 1 : ''}^")
    end
    shape :for_patient, resource: "health-factors", verb: "GET", path: "/patients/{dfn}/health-factors"

    # Add a health factor to an open visit.
    #
    # INP layout (BGOVHF.m:44; parsed :48-56,:68): HF Type IEN[1]^
    # V File IEN[2]^Visit IEN[3]^Severity[4]^Provider IEN[5]^Quantity[6]^
    # Comment[7]^Event dt[8]. factor_code is the HEALTH FACTOR (#9999999.64)
    # type IEN — the routine reads it numerically (TYPE=+INP — BGOVHF.m:48).
    # The patient is implied by the visit; dfn is validated but not on the
    # wire. Returns the saved V HEALTH FACTOR IEN (BGOVHF.m:83).
    def add(dfn, visit_ien, factor_code, level:, narrative: nil, provider_duz: nil, quantity: nil)
      return failure if invalid_id?(dfn) || invalid_id?(visit_ien) || blank?(factor_code)

      inp = [
        factor_code.to_s,
        "",                 # V File IEN — empty for a new entry
        visit_ien.to_s,
        level.to_s,
        provider_duz.to_s,
        quantity.to_s,
        narrative.to_s
      ].join("^")
      raw = DataMapper.health_factor_set.fetch_scalar(inp)

      saved_ien = raw.to_s.match(/\A\d+/)&.to_s&.to_i
      {
        success: !saved_ien.nil? && saved_ien.positive?,
        ien: saved_ien,
        raw: raw
      }
    rescue RpmsRpc::Client::FrameTooLongError => e
      # A value the wire would mis-frame is refused before anything is sent
      # (#472); the failure shape says why instead of raising.
      failure.merge(error: e.message)
    end
    shape :add, resource: "health-factors", verb: "POST", path: "/patients/{dfn}/health-factors"

    # The health factors VueCentric's Health Factors component offers for
    # entry: BGOVHF GETTYPES (GETTYPES^BGOVHF), in CIAV VUECENTRIC.
    #
    #   entry_types(learning_only: false)
    #     => [{ ien:, name:, category:, sex:, entry_type:, quantity_phrase:,
    #           level_phrase:, dated: }, ...]
    #
    # Each HEALTH FACTORS (#9999999.64) entry that is not inactive (.13 at an
    # IHS site), categories and factors alike, in IEN order: name is NAME
    # (.01), category its CATEGORY's (.03) name, sex .05, entry_type ENTRY
    # TYPE (.1, "C" a category, "F" a factor), quantity_phrase and
    # level_phrase .11 and .12, each nil when blank. dated is true for a
    # factor on the BGO HF START/END DATES parameter, which takes a start
    # and end date. learning_only: true keeps the entries under a learning
    # category ($$ISLEARN^BGOVHF). A row without an IEN, or a DATED flag
    # that is neither 0 nor 1, raises Client::RpcError.
    def entry_types(learning_only: false)
      DataMapper.health_factor_entry_types.lines!(learning_only ? "2" : "").map do |line|
        p = line.split("^", -1)
        raise Client::RpcError, RpmsRpc.sanitize_error("BGOVHF GETTYPES answered #{line.inspect}, not its eight pieces") unless p[4].to_s.match?(/\A[1-9]\d*\z/) && %w[0 1].include?(p[7])

        { ien: p[4].to_i, name: p[0], category: present(p[1]), sex: present(p[2]), entry_type: present(p[3]),
          quantity_phrase: present(p[5]), level_phrase: present(p[6]), dated: p[7] == "1" }
      end
    end
    shape :entry_types, resource: "health-factors", verb: "GET", path: "/health-factors/entry-types"

    private

    def present(value)
      value.to_s.strip.empty? ? nil : value
    end

    def failure
      { success: false, ien: nil, raw: nil }
    end

    def invalid_id?(value)
      value.nil? || value.to_s.strip.empty? || value.to_i <= 0
    end

    def blank?(value)
      value.nil? || value.to_s.strip.empty?
    end
  end
end
