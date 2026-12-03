# frozen_string_literal: true

require_relative "../shape"
require_relative "../mappings"
require_relative "ddr_fileman"

module RpmsRpc
  # Symbolic API for patient immunization records.
  #
  # Underlying RPCs:
  #   - BGOVIMM GET (for_patient, find): the patient's V IMMUNIZATION
  #     history, the read VueCentric's immunization component uses
  #     (GET^BGOVIMM -> GET^BGOVIMM5)
  #   - BGOVIMM PROFILE (text_summary): the Immunization Profile text
  #   - BGOVIMM GET with "F" (forecast): the vaccines the patient is due for
  #   - BGOVIMM SET (record): a dose given on a visit, the write the same
  #     component files it with (SET^BGOVIMM -> ADDEDIT^BIRPC3)
  #
  # `for_patient` and `find` once sent BIPC IMMLIST / IMMGET, names no
  # built image registers (#207). They are kept, rebuilt on BGOVIMM GET.
  module Immunization
    extend self
    extend Shape::Declarable

    # V IMMUNIZATION, the file BGOVIMM GET reads.
    V_IMMUNIZATION_FILE = "9000010.11"

    # The patient's immunizations, one hash per dose:
    #   :ien (V IMMUNIZATION IEN), :vaccine_display (the vaccine's name),
    #   :occurrence_datetime (event date, a Time), :lot_number, :site,
    #   :dose_quantity, :performer_duz, :performer_name, :manufacturer.
    # The keys are the removed read's, less those GET^BGOVIMM5 does not
    # return (:vaccine_code as CVX, :status, :expiration_date, :route,
    # :dose_unit, :vfc_eligibility_code, :funding_source); a key with no
    # value is left out. A refused or failed read raises; an empty list
    # means none on file.
    def for_patient(dfn)
      return [] if invalid_id?(dfn)

      DataMapper.immunization_list.fetch_many("#{dfn}^I")
                .select { |row| row[:record_type] == "I" }
                .map { |row| dose(row) }
    end
    shape :for_patient, resource: "immunizations", verb: "GET", path: "/patients/{dfn}/immunizations"

    # One of the patient's immunizations by V IMMUNIZATION IEN, as
    # for_patient returns it. BGOVIMM GET reads by patient, so find reads
    # the patient's own history and picks the dose from it: an IEN that is
    # not on that list answers nil, whoever's dose it is, and no other
    # patient's history is read. find once asked FileMan (DDR GETS ENTRY
    # DATA, V IMMUNIZATION .02) whose dose an IEN was and read that
    # patient's history, so it answered any patient's dose and the row named
    # no patient (rpms-rpc#919; Medication.find, rpms-rpc#837). nil, with
    # nothing sent, for a DFN or an IEN that is not a positive integer.
    def find(dfn, ien)
      return nil unless positive_id?(dfn) && positive_id?(ien)

      for_patient(dfn).find { |row| row[:ien] == ien.to_s }
    end
    shape :find, resource: "immunizations", verb: "GET", path: "/patients/{dfn}/immunizations/{ien}"

    # The patient's Immunization Profile as text, one line per profile line:
    # BGOVIMM PROFILE, the read VueCentric's immunization component shows
    # (see the :immunization_profile mapping). A patient not in the
    # Immunization Register gets the package's three lines saying so. When
    # the package reports an error (text on the $C(31)$C(31) end line, or
    # that line rewritten as -1082^text: no profile produced, deceased
    # patient) this raises RpcError; it never returns an error as a
    # summary. nil for an
    # invalid DFN, sent nowhere.
    #
    # It once sent the DFN to BEHOCIR GETTXT, which is a SNOMED CT term
    # lookup (GETTXT^BEHOCIR, BEHOCIR.m:101-109) and answered "^" for every
    # patient (#656).
    def text_summary(dfn)
      return nil if invalid_id?(dfn)

      mapping = DataMapper.immunization_profile
      lines = mapping.in_context { profile_lines(RpmsRpc.client, mapping.rpc_name, dfn.to_s) }
      profile_text(mapping.rpc_name, lines)
    end
    shape :text_summary, resource: "immunizations", verb: "GET", path: "/patients/{dfn}/immunizations/text-summary"

    # The Immunization package produced no forecast for the patient, and
    # said why: +code+ is its BI TABLE ERROR CODE number (314: forecasting
    # is disabled in the site parameters) and +package_message+ its text.
    # Never an empty due list.
    class ForecastError < RpmsRpc::Client::RpcError
      attr_reader :code, :package_message

      def initialize(rpc, package_message, code)
        @package_message = package_message
        @code = code
        super(code ? "#{rpc}: #{package_message} ##{code}" : "#{rpc}: #{package_message}")
      end
    end

    # The vaccines the patient is due for, as the Immunization package
    # forecasts them: BGOVIMM GET with "F", the due list VueCentric's
    # immunization component shows (see the :immunization_forecast mapping):
    #
    #   forecast("2") => [{ vaccine: "HEP B", status: "past due", risk_based: false }, ...]
    #
    # [] when the package answers "No immunizations due.". When it produced
    # no forecast (forecasting disabled, the forecaster failed, a deceased
    # patient) this raises ForecastError with the package's own text; it
    # never returns that as a due vaccine or as none due. nil for an invalid
    # DFN, sent nowhere.
    def forecast(dfn)
      return nil if invalid_id?(dfn)

      rows = DataMapper.immunization_forecast.fetch_many("#{dfn}^F").select { |row| row[:record_type] == "F" }
      rows.filter_map { |row| forecast_row(row) }
    end
    shape :forecast, resource: "immunizations", verb: "GET", path: "/patients/{dfn}/immunizations/forecast"

    NONE_DUE = "No immunizations due."
    RISK_BASED = "*RB*"

    # V IMMUNIZATION's INJECTION SITE and VOLUME, the two values record
    # checks against the file's own definition before it sends them.
    SITE_FIELD = ".09"
    VOLUME_FIELD = ".11"

    # Record a dose of a vaccine given on a visit, as VueCentric's
    # immunization component files it: BGOVIMM SET (see the :immunization_set
    # mapping), which files the V IMMUNIZATION through the Immunization
    # package (ADDEDIT^BIRPC3).
    #
    #   record(dfn: 99902, visit_ien: 125, vaccine_ien: 243, lot: 2, site: "LDI", volume: 0.5)
    #     => { success: true, ien: 4, raw: "4", error: nil, message: nil }
    #
    # vaccine_ien is the IMMUNIZATION (#9999999.14) IEN, lot the IMMUNIZATION
    # LOT (#9999999.41) IEN (ImmunizationLot.list), site the INJECTION SITE as
    # its code or its name ("LDI" or "Left Deltoid IM"), and volume the dose in
    # mL. provider_duz is who gave the dose, the signed-on user unless given:
    # SET^BGOVIMM files no provider when none is sent.
    #
    # SET^BGOVIMM files a site the field does not accept as no site, and a
    # volume as sent, unchecked (seen live on the demo image: "abc" filed as
    # the volume). So a site or volume is checked first with DDR VALIDATOR
    # against V IMMUNIZATION's own field, and only its internal value is sent;
    # one the field refuses files nothing and answers error :invalid_site or
    # :invalid_volume with FileMan's text as message. A lot is sent only as a
    # number: the routine drops any other value (S:LOT). An id that is not a
    # positive integer is refused before anything is sent (error :invalid_id).
    #
    # The package's refusals come back as error :refused, raw the reply and
    # message its text: a visit that does not exist (-1003), is locked, or is
    # not the patient's (-1062), and -1082 for what the Immunization package
    # refuses, with its code (an inactive vaccine #429, a second dose of the
    # vaccine on the same date #423, a lot not on file #512).
    def record(dfn:, visit_ien:, vaccine_ien:, lot: nil, site: nil, volume: nil, provider_duz: nil)
      provider_duz ||= RpmsRpc.client.duz
      ids = [ dfn, visit_ien, vaccine_ien, provider_duz ] + (lot.nil? ? [] : [ lot ])
      return record_refusal(:invalid_id) unless ids.all? { |id| positive_id?(id) }

      mapping = DataMapper.immunization_set
      mapping.in_context do
        site_code = site.nil? ? "" : field_value(SITE_FIELD, site)
        return record_refusal(:invalid_site, message: site_code[:message]) if site_code.is_a?(Hash)

        volume_value = volume.nil? ? "" : field_value(VOLUME_FIELD, volume)
        return record_refusal(:invalid_volume, message: volume_value[:message]) if volume_value.is_a?(Hash)

        inp = [ visit_ien, "", dfn, vaccine_ien, "", provider_duz, "", "", "", lot, "", "", "", site_code, volume_value ]
        recorded(mapping.fetch_scalar(inp.join("^")))
      end
    end
    shape :record, resource: "immunizations", verb: "POST", path: "/patients/{dfn}/immunizations"

    private

    # The value's internal form, as DDR VALIDATOR resolves it for the V
    # IMMUNIZATION field, or { message: } with FileMan's reason it refused it.
    def field_value(field, value)
      checked = DdrFileman.validate_field(file: V_IMMUNIZATION_FILE, iens: "+1,", field: field, value: value.to_s)
      return { message: "DDR VALIDATOR did not answer" } if checked.nil?
      return checked[:internal] if checked[:valid]

      { message: checked[:errors].join(" ").then { |text| text.empty? ? "not a valid value" : text } }
    end

    # SET^BGOVIMM answers the V IMMUNIZATION IEN, or -n^text.
    def recorded(raw)
      ien = raw.to_s[/\A[1-9]\d*\z/]&.to_i
      return { success: true, ien: ien, raw: raw, error: nil, message: nil } if ien

      record_refusal(:refused, raw: raw, message: raw.to_s.split("^", 2)[1])
    end

    def record_refusal(error, raw: nil, message: nil)
      { success: false, ien: nil, raw: raw, error: error, message: message }
    end

    # One "F" row: a due vaccine, nil for the none-due line, or the
    # package's error (text ending " #<code>", no status piece) raised.
    def forecast_row(row)
      item = row[:item].to_s.strip
      status = row[:status].to_s
      if status.strip.empty?
        return nil if item == NONE_DUE

        text, code = item.match(/\A(.*?)\s*#(\d+)\z/)&.captures
        raise ForecastError.new(DataMapper.immunization_forecast.rpc_name, text || item, code&.to_i)
      end

      { vaccine: item, status: status.delete(RISK_BASED).strip, risk_based: status.include?(RISK_BASED) }
    end

    # The reply's lines. BmxClient#call_rpc reads $C(31) as a recordset's
    # end marker and the byte after it as a query error, so over BMX the
    # profile is read raw: the data, after the security and application
    # packets (which still raise), split at CR LF. Every other client splits
    # it itself.
    def profile_lines(client, rpc, dfn)
      return client.call_rpc_raw(rpc, dfn).to_s.split(/\r?\n/) if defined?(RpmsRpc::BmxClient) && client.is_a?(RpmsRpc::BmxClient)

      Array(client.call_rpc(rpc, dfn)).map(&:to_s)
    end

    # IMMPROF^BIRPC ends every line with $C(30) and the reply with a line of
    # $C(31)$C(31) and the error text, if any (BIRPC.m:268-275). The CIA
    # reply grammar turns the two $C(31) into spaces and splits each line at
    # its $C(30); another client may keep the bytes. Either way, with the
    # $C(30)s gone and the empty lines they leave dropped, the end line is
    # the last line, and it is blank once its $C(31)s are gone. A blank
    # profile line is " " (BIRPC.m:268) and reads "". When no line came
    # before it, PROFILE^BGOVIMM2 rewrites the end line as -1082^text
    # (BGOVIMM2.m:131), which is not blank either.
    def profile_text(rpc, lines)
      lines = lines.map { |line| line.delete("\x1E") }.reject(&:empty?)
      trailer = lines.pop&.delete("\x1F")
      raise RpmsRpc::Client::RpcError, "#{rpc}: the reply has no end line" if trailer.nil?
      raise RpmsRpc::Client::RpcError, "#{rpc}: #{trailer.strip}" unless trailer.strip.empty?

      lines.map(&:rstrip).join("\n")
    end

    def dose(row)
      performer_duz, performer_name = pair(row[:performer])
      {
        ien: row[:ien],
        vaccine_display: row[:vaccine_display],
        occurrence_datetime: row[:occurrence_datetime],
        lot_number: row[:lot_number],
        site: pair(row[:site]).last,
        dose_quantity: row[:dose_quantity],
        performer_duz: performer_duz,
        performer_name: performer_name,
        manufacturer: row[:manufacturer]
      }.compact
    end

    # "IEN~NAME" (GI1^BGOVIMM5, BGOVIMM5.m:323-326) -> [IEN, NAME].
    def pair(value)
      return [ nil, nil ] if value.nil?

      ien, name = value.split("~", 2)
      [ ien.to_s.empty? ? nil : ien, name.to_s.empty? ? nil : name ]
    end

    def positive_id?(value)
      value.to_s.match?(/\A[1-9]\d*\z/)
    end

    def invalid_id?(value)
      value.nil? || value.to_s.strip.empty? || value.to_i <= 0
    end
  end
end
