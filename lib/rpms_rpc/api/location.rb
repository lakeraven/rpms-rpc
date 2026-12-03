# frozen_string_literal: true

require_relative "../shape"
require_relative "../mappings"
require_relative "ddr_fileman"

module RpmsRpc
  # One HOSPITAL LOCATION (#44) by IEN, read with the registered generic
  # FileMan read DDR GETS ENTRY DATA (GETS^DIQ; GETSC^DDR2, DDR2.m:22-43), in
  # CIAV VUECENTRIC. The earlier BHDO HOSP LOC DATA name was registered
  # nowhere (#207). Whether a location takes inpatient medication orders in
  # a clinic is ORIMO IMOLOC (IMOLOC^ORIMO).
  module Location
    extend self
    extend Shape::Declarable

    FILE = 44
    # .01 NAME, 1 ABBREVIATION, 2 TYPE (set: C CLINIC, W WARD, M MODULE, Z
    # OTHER LOCATION, N NON-CLINIC STOP, F FILE AREA, I IMAGING, OR
    # OPERATING ROOM), 3.5 DIVISION (pointer to MEDICAL CENTER DIVISION #40.8).
    SEARCH_MAX = 100
    FIELDS = { name: ".01", abbreviation: "1", type: "2", division: "3.5" }.freeze

    # { ien:, name:, abbreviation:, type:, division: }, or nil for an
    # invalid or unknown IEN (DDR answers "[ERROR]") or no broker reply.
    # type and division are the external forms ("CLINIC", the division's
    # name); an empty field is nil.
    def find(ien)
      return nil unless ien.to_s.match?(/\A\d+\z/) && ien.to_i.positive?

      got = DdrFileman.gets_entry(file: FILE, iens: "#{ien.to_i},", fields: FIELDS.values.join(";"), flags: "IE")
      return nil if got.nil? || got[:error]

      values = FIELDS.transform_values { |field| presence(got[:fields].dig(field, :external)) }
      return nil if values[:name].nil?

      { ien: ien.to_i, **values }
    end
    shape :find, resource: "locations", verb: "GET", path: "/locations/{ien}"

    # Locations whose name starts with name, through LIST^DIC over the "B"
    # index (see DdrFileman.lister): [{ ien:, name: }], at most SEARCH_MAX, []
    # when none match, nil with no broker reply. #44 names are upper case.
    def search(name)
      listing = DdrFileman.lister(file: FILE, fields: FIELDS[:name], part: name.to_s.upcase, xref: "B", max: SEARCH_MAX)
      return nil if listing.nil?
      return [] if listing[:error]

      listing[:entries].map { |entry| { ien: entry[:ien].to_i, name: entry[:pieces]&.first } }
    end
    shape :search, resource: "locations", verb: "GET", path: "/locations"

    # Whether a location is authorized for inpatient medications ordered in
    # a clinic (IMO), as the order dialogs ask: ORIMO IMOLOC (IMOLOC^ORIMO),
    # in OR CPRS GUI CHART, sent the location and the patient. The routine
    # answers 0 or more for an authorized location. On RPMS the scheduling
    # check is commented out (IHS/MSC), so a location is authorized when it
    # is a CLINIC whose ADMINISTER INPATIENT MEDS? (#44, 2802) is YES, and
    # otherwise answers -3 (-1 on a build without PSJ*5.0*111).
    #
    #   imo_authorized?(dfn, location_ien) => false
    #
    # nil, with nothing sent, for a DFN or a location that is not a positive
    # integer. A reply that is not an integer raises Client::RpcError.
    def imo_authorized?(dfn, location_ien)
      return nil unless [ dfn, location_ien ].all? { |id| id.to_s.match?(/\A[1-9]\d*\z/) }

      raw = DataMapper.location_imo_authorized.fetch_scalar(location_ien.to_s, dfn.to_s).to_s
      raise Client::RpcError, RpmsRpc.sanitize_error("ORIMO IMOLOC answered #{raw.inspect}, not an integer") unless raw.match?(/\A-?\d+\z/)

      raw.to_i >= 0
    end
    shape :imo_authorized?, resource: "locations", verb: "GET", path: "/patients/{dfn}/locations/{location_ien}/imo-authorized"

    # A page of clinics, as VueCentric's encounter location picker pages
    # through them: BEHOENCX CLINLOC (CLINLOC^BEHOENCX -> HOSPLOC), in CIAV
    # VUECENTRIC.
    #
    #   clinics("DEMO", max: 3) => [{ ien:, name:, service_category: }, ...]
    #
    # The HOSPITAL LOCATION (#44) entries after +from+ on the B index,
    # ascending (descending: true walks back), at most +max+ of them, that
    # are active ($$ACTLOC) and of TYPE CLINIC (BEHOENCX.m:201-213). With
    # +appointments_from+ (a Date), only clinics with an appointment from
    # that day through +appointments_to+ (the same day when nil).
    # service_category is the clinic's CLINIC SERVICE CATEGORY at an IHS
    # site (^BSDSC piece 12: A ambulatory, C chart review, ...), nil when
    # unset. +max+ that is not a positive integer raises ArgumentError before
    # anything is sent.
    def clinics(from = "", descending: false, max: 44, appointments_from: nil, appointments_to: nil)
      raise ArgumentError, "max must be a positive integer" unless max.to_s.match?(/\A[1-9]\d*\z/)

      start, stop = [ appointments_from, appointments_to ].map { |date| date ? FilemanDateParser.format_date(date) : "" }
      DataMapper.clinic_locations.lines!(from.to_s, descending ? "-1" : "1", max.to_s, start, stop).map do |line|
        ien, name, category = line.split("^", -1)
        raise Client::RpcError, "BEHOENCX CLINLOC answered a row without a location IEN" unless ien.to_s.match?(/\A[1-9]\d*\z/)

        { ien: ien.to_i, name: name.to_s, service_category: presence(category) }
      end
    end
    shape :clinics, resource: "locations", verb: "GET", path: "/locations/clinics"

    # Whether a location's stop code is +stop_code+, as VueCentric checks a
    # clinic before it offers a stop-code-specific component: BEHOENCX
    # ISSTOPCD (ISSTOPCD^BEHOENCX), in CIAV VUECENTRIC.
    #
    #   stop_code?(10, "13") => true
    #
    # True when the AMIS REPORTING STOP CODE (#40.7, 1) of the location's
    # STOP CODE NUMBER (#44, 8) is +stop_code+, compared as text
    # (BEHOENCX.m:375-377): an IHS clinic code such as "13", "06" or "C4".
    # nil, with nothing sent, for a location that is not a positive integer
    # or a stop code that is not one to three digits or capital letters. A
    # reply that is not 1 or 0 raises Client::RpcError.
    def stop_code?(location_ien, stop_code)
      return nil unless location_ien.to_s.match?(/\A[1-9]\d*\z/) && stop_code.to_s.match?(/\A[0-9A-Z]{1,3}\z/)

      raw = DataMapper.location_stop_code.lines!(location_ien.to_s, stop_code.to_s).first.to_s
      raise Client::RpcError, "BEHOENCX ISSTOPCD answered #{raw.inspect}, neither 1 nor 0" unless %w[0 1].include?(raw)

      raw == "1"
    end
    shape :stop_code?, resource: "locations", verb: "GET", path: "/locations/{location_ien}/stop-code"

    private

    def presence(value)
      value.to_s.empty? ? nil : value.to_s
    end
  end
end
