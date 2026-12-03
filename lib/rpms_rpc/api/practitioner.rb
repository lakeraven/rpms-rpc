# frozen_string_literal: true

require_relative "../shape"
require_relative "ddr_fileman"
require_relative "../context_scope"
require_relative "../fileman_date_parser"

module RpmsRpc
  module Practitioner
    extend self
    extend Shape::Declarable

    # The option that lists TIU DIV AND CLASS INFO, and the one that lists
    # DDR GETS ENTRY DATA (the pinned build's reach face).
    ROLES_CONTEXT = "OR CPRS GUI CHART"
    FILEMAN_CONTEXT = "CIAV VUECENTRIC"

    # NEW PERSON (#200): .01 NAME, 53.5 PROVIDER CLASS (pointer to #7),
    # 29 SERVICE/SECTION (pointer to #49).
    USER_FIELDS = %w[.01 53.5 29].freeze

    # NEW PERSON (#200) fields read by #detail. #200 has no SPECIALTY
    # field. Two fields are multiples and are NOT read, because DDR GETS
    # ENTRY DATA on file 200 files a multiple's values under its subfile,
    # never as a row of file 200:
    #   8932.1 PERSON CLASS         ^DD(200,8932.1,0) = "...^200.05P^^USC1;0"
    #   54.2 STATE ISSUING DEA NUMBER  ^DD(200,54.2,0) = "...^200.55P^^PS2;0"
    #   8 TITLE
    #   29 SERVICE/SECTION
    #   41.97 AUTHORIZE RELEASE OF NPI
    #   41.98 NPI ENTRY STATUS
    #   41.99 NPI
    #   53.2 DEA#
    #   53.5 PROVIDER CLASS
    #   747.44 DEA EXPIRATION DATE
    DETAIL_FIELDS = %w[8 29 41.97 41.98 41.99 53.2 53.5 747.44].freeze

    # ORWU USERINFO takes no params and returns the authenticated
    # session user's info, not an arbitrary IEN's. find(ien) succeeds
    # iff ien matches the session user's DUZ; for arbitrary-IEN lookup
    # see rr-fyf — no currently-mapped RPC supports that path.
    def find(ien)
      return nil if ien.nil? || ien.to_i <= 0

      result = DataMapper.practitioner_info.fetch_one
      return nil if result.nil? || result[:duz].to_i != ien.to_i

      result.merge(ien: result[:duz])
    end
    shape :find, resource: "practitioners", verb: "GET", path: "/practitioners/{ien}"

    # Users whose names start at name_pattern, from ORWU NEWPERS (NEWPERS^ORWU:
    # FROM, DIR, KEY). key: a SECURITY KEY name; only users holding it are
    # listed, as VueCentric's provider selection asks with PROVIDER. Without a
    # key, every active user is listed.
    def search(name_pattern, key: nil)
      params = [ name_pattern.to_s, "1" ]
      params << key.to_s unless key.to_s.empty?
      DataMapper.practitioner_list.fetch_many(*params)
    end
    shape :search, resource: "practitioners", verb: "GET", path: "/practitioners"

    # A page of NEW PERSON (#200) names, as VueCentric's person pickers page
    # through them: BEHOUSCX NEWPERS (NEWPERS^BEHOUSCX), in CIAV VUECENTRIC.
    #
    #   names_from("PROF", key: "PROVIDER", max: 10) => [{ ien:, name: }, ...]
    #
    # The names after +from+ on the B index, ascending (descending: true
    # walks back), at most +max+ of them, each with its entry's IEN, as
    # NEWPERS^BEHOUSCX lists them (BEHOUSCX.m:52-71): only holders of +key+
    # when one is given; only users active on +active_on+ (a Date, today
    # when nil) unless active_only: false; only users of the signed-on
    # division, or of none, unless division_only: false. #search reads
    # ORWU NEWPERS, which has no division, date or count. +max+ that is not
    # a positive integer, or a key that carries "^", raises ArgumentError
    # before anything is sent.
    def names_from(from = "", key: nil, active_on: nil, active_only: true, division_only: true, descending: false, max: 44)
      raise ArgumentError, "max must be a positive integer" unless max.to_s.match?(/\A[1-9]\d*\z/)
      raise ArgumentError, "key must not carry ^" if key.to_s.include?("^")

      filter = "#{'A' if active_only}#{'D' if division_only}"
      date = active_on ? FilemanDateParser.format_date(active_on) : ""
      DataMapper.person_names.lines!(from.to_s, descending ? "-1" : "1", key.to_s, date, filter, max.to_s).map do |line|
        ien, name = line.split("^", 2)
        raise Client::RpcError, "BEHOUSCX NEWPERS answered a row without a NEW PERSON IEN" unless ien.to_s.match?(/\A[1-9]\d*\z/)

        { ien: ien.to_i, name: name.to_s }
      end
    end
    shape :names_from, resource: "practitioners", verb: "GET", path: "/practitioners/names-from"

    # The roles RPMS records for one user, by NEW PERSON IEN (#167):
    #
    #   { duz:, name:, provider_class:, service_section:,
    #     divisions: [{ ien:, name: }], user_classes: [{ ien:, name: }] }
    #
    # divisions are the INSTITUTIONs (#4) the user may sign on to, and
    # user_classes the USR CLASSes (#8930) the user is an active member of
    # today, from TIU DIV AND CLASS INFO (see :practitioner_roles). The name,
    # PROVIDER CLASS and SERVICE/SECTION are the user's own fields, and every
    # name is the external form DDR GETS ENTRY DATA reads. A division or class
    # whose name is nil points at no entry: the IEN is what the user's record
    # holds.
    #
    # nil for an invalid or unknown IEN, or no broker reply. USERINFO answers
    # for any number (every number is a member of USER, USRLM.m:6), so the
    # user is read first. An IEN is a positive whole number: Kernel's system
    # entries .5 POSTMASTER and .6 SHARED,MAIL are not people, and answer nil.
    # Binds each RPC's option and restores the caller's.
    def roles(duz)
      return nil unless duz.to_s.match?(/\A\d+\z/) && duz.to_i.positive?

      user, names = nil, {}
      ContextScope.scoped(RpmsRpc.client, FILEMAN_CONTEXT) do
        user = DdrFileman.gets_entry(file: 200, iens: "#{duz.to_i},", fields: USER_FIELDS.join(";"), flags: "IE")
      end
      return nil if user.nil? || user[:error]

      field = ->(f) { presence(user[:fields].dig(f, :external)) }
      return nil if field.(".01").nil?

      rows = ContextScope.scoped(RpmsRpc.client, ROLES_CONTEXT) do
        DataMapper.practitioner_roles.fetch_many(duz.to_i.to_s)
      end
      ContextScope.scoped(RpmsRpc.client, FILEMAN_CONTEXT) do
        names = { "D" => 4, "C" => 8930 }.to_h do |kind, file|
          [ kind, rows.select { |r| r[:kind] == kind }.map { |r| { ien: r[:ien].to_i, name: entry_name(file, r[:ien]) } } ]
        end
      end

      {
        duz: duz.to_i,
        name: field.(".01"),
        provider_class: field.("53.5"),
        service_section: field.("29"),
        divisions: names["D"],
        user_classes: names["C"]
      }
    end
    shape :roles, resource: "practitioners", verb: "GET", path: "/users/{duz}/practitioners/roles"

    # One NEW PERSON (#200) entry, by DUZ, from DDR GETS ENTRY DATA in
    # CIAV VUECENTRIC (DETAIL_FIELDS):
    #
    #   { duz:, title:, service_section:, provider_class:,
    #     npi:, npi_entry_status:, dea_number:, dea_expires: }
    #
    # Values are the external form. npi is non-nil only when 41.97
    # AUTHORIZE RELEASE OF NPI has internal "1" exactly. ^DD(200,41.97,0) is
    # the set "1:Yes", so "1" is the only non-empty internal the field can
    # hold; anything else, including "Y", "YES", and empty, withholds it
    # (fail closed). npi_entry_status is the label of the 41.98 set
    # (N:NEEDS ENTRY;E:EXEMPT;D:DONE), not its code. dea_expires is a Date
    # from the 747.44 internal FileMan date, nil when that value is empty or
    # unparseable.
    #
    # nil for a blank or non-positive DUZ (the same guard as #roles), no
    # broker reply, a FileMan error, or a reply with no field rows.
    def detail(duz)
      return nil unless duz.to_s.match?(/\A\d+\z/) && duz.to_i.positive?

      reply = ContextScope.scoped(RpmsRpc.client, FILEMAN_CONTEXT) do
        DdrFileman.gets_entry(file: 200, iens: "#{duz.to_i},", fields: DETAIL_FIELDS.join(";"), flags: "IE")
      end
      return nil if reply.nil? || reply[:error] || reply[:fields].empty?

      fields = reply[:fields]
      field = ->(number) { presence(fields.dig(number, :external)) }
      # Internal "1" is the only value treated as release authorized.
      npi = fields.dig("41.97", :internal) == "1" ? field.("41.99") : nil

      {
        duz: duz.to_i,
        title: field.("8"),
        service_section: field.("29"),
        provider_class: field.("53.5"),
        npi: npi,
        npi_entry_status: field.("41.98"),
        dea_number: field.("53.2"),
        dea_expires: FilemanDateParser.parse_date(fields.dig("747.44", :internal))
      }
    end
    shape :detail, resource: "practitioners", verb: "POST", path: "/users/{duz}/practitioners"

    private

    # .01 of one entry, external; nil when FileMan has none.
    def entry_name(file, ien)
      got = DdrFileman.gets_entry(file: file, iens: "#{ien.to_i},", fields: ".01", flags: "E")
      got.nil? || got[:error] ? nil : presence(got[:fields].dig(".01", :external))
    end

    def presence(value)
      value.to_s.empty? ? nil : value.to_s
    end
  end
end
