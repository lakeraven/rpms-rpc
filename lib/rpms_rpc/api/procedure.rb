# frozen_string_literal: true

require_relative "../shape"
require "date"
require_relative "../mappings"
require_relative "../context_scope"
require_relative "ddr_fileman"

module RpmsRpc
  # Symbolic API for visit procedures (CPT codes). Read via BGOVCPT GET;
  # write via BEHOENPC SAVE, the encounter write VueCentric uses
  # (rpms-rpc#524, #645).
  #
  # `for_patient` once sent ORWPCE PROCEDURE LIST, a name no built image
  # registers (#207). It is kept, rebuilt on BGOVCPT GET (GET^BGOVCPT), the
  # V CPT read VueCentric's procedure component uses.
  module Procedure
    extend self
    extend Shape::Declarable

    # The patient's V CPT entries, one hash per entry:
    #   :ien (V CPT IEN), :visit_ien, :date (the visit date, a Date),
    #   :cpt_code, :cpt_name, :name (the provider narrative, or the CPT name
    #   when none was filed), :diagnosis, :modifier_1, :modifier_2
    #   (CODE~NAME), :quantity, :provider (name), :facility.
    # V CPT carries no status, so there is no :status key. A refused or
    # failed read raises; an empty list means none on file.
    def for_patient(dfn)
      return [] if invalid_id?(dfn)

      DataMapper.procedure_list.fetch_many(dfn.to_s).map do |row|
        row.merge(date: visit_date(row[:date]))
      end
    end
    shape :for_patient, resource: "procedures", verb: "GET", path: "/patients/{dfn}/procedures"

    # File a CPT on a patient's visit, through BEHOENPC SAVE with one CPT
    # line: HDR (the visit, by its location, date, category and IEN), VST^PT
    # (the patient) and CPT+^code^^^^^quantity. "+" always adds a V CPT
    # (STORE^BEHOENPC). The CPT line files the code (.01) and quantity
    # (.16) only (CPT^BEHOENPC: SET(.16,7),STORE(.18)); the narrative and
    # modifier pieces it documents are not filed, so a caller that passes
    # either gets ArgumentError rather than a silent drop. No POV line is
    # sent, so the SNOMED concept a POV carries in piece 9 (POV^BEHOENPC,
    # rpms-rpc#704) does not arise here: CPT^BEHOENPC and STORE^BEHOENPC
    # use no piece the gem leaves empty as a subscript.
    #
    # The visit is read first (VISIT .01, .05, .07, .22): nothing is sent
    # unless it is this patient's (:not_found, :wrong_patient): the build
    # files the V CPT for the visit's patient whatever VST^PT names (seen on
    # the pinned build), so a mismatch would land on the other chart. The
    # build answers 0 and files nothing for a CPT code it cannot resolve
    # (CPT^BEHOENPC skips STORE when $$CPT^ICPTCOD fails), so the patient's
    # V CPT rows are read before and after (BGOVCPT GET): success is a new
    # row on this visit with this code, and its IEN is returned. A visit
    # the build will not change any more answers -1^text.
    #
    # The save answers no IEN, so when another session filed the same code
    # on the same visit between the two reads, more than one new row matches
    # and none can be told to be this call's: the CPT is filed (success:
    # true, so a caller does not file it again), its IEN is nil and error: is
    # :ambiguous.
    #
    # Returns { success:, ien:, raw: }, plus error: on a refusal or an
    # ambiguous IEN.
    def add(dfn, visit_ien, cpt_code, modifiers: [], narrative: nil, quantity: 1)
      unless Array(modifiers).empty? && narrative.to_s.empty?
        raise ArgumentError, "BEHOENPC SAVE's CPT line files no modifiers or narrative; send neither"
      end
      return failure if invalid_id?(dfn) || invalid_id?(visit_ien) || blank?(cpt_code)
      return failure if quantity.nil? || quantity.to_i <= 0

      ContextScope.scoped(RpmsRpc.client, CONTEXT) do
        visit = visit_fields(visit_ien)
        next failure.merge(error: :not_found) if visit.nil?
        next failure.merge(error: :wrong_patient) unless visit[".05"] == dfn.to_s

        before = for_patient(dfn).map { |row| row[:ien] }
        raw = DataMapper.encounter_save.fetch_scalar(encounter_lines(dfn, visit_ien, visit, cpt_code, quantity),
                                                     "0", visit[".22"])
        next { success: false, ien: nil, raw: raw } unless raw.to_s == "0"

        filed = for_patient(dfn).select do |row|
          !before.include?(row[:ien]) && row[:visit_ien] == visit_ien.to_s && row[:cpt_code] == cpt_code.to_s
        end
        next { success: false, ien: nil, raw: raw, error: :not_filed } if filed.empty?
        next { success: true, ien: nil, raw: raw, error: :ambiguous } if filed.size > 1

        { success: true, ien: filed.first[:ien].to_i, raw: raw }
      end
    rescue RpmsRpc::Client::FrameTooLongError => e
      # A value the wire would mis-frame is refused before anything is sent
      # (#472); this API's contract is a failure hash, so it says why.
      failure.merge(error: e.message)
    end
    shape :add, resource: "procedures", verb: "POST", path: "/patients/{dfn}/procedures"

    # The E&M service levels VueCentric's E&M component offers for a visit:
    # BGOVEM GETSL (GETSL^BGOVEM), in CIAV VUECENTRIC.
    #
    #   em_service_levels(clinic_stop: "01")
    #   => [{ service_type_ien: 6, service_type: "OFFICE OR OTHER OUTPATIENT SERVICES",
    #         level_iens: [1, 2], level: "OFFICE VISIT", codes: 9 }, ...]
    #
    # The levels (PTTYPE, #90362.251) of one service type (#90362.25), by
    # PRINT NAME (.02), levels of the same name in one row; codes is how
    # many E&M codes they hold, and em_codes lists them (BGOVEM.m:8-58).
    # The service type is +service_type+ (an IEN, or a TYPE name) when
    # given; else the one the BGO E&M SERVICE LEVEL DEFAULT parameter names
    # for the clinic stop, else OFFICE OR OTHER OUTPATIENT SERVICES. With
    # neither, it is HOSPITAL INPATIENT AND OBSERVATION CARE SERVICES, the
    # routine's choice for an inpatient visit, which has no clinic stop.
    # ArgumentError, before anything is sent, for a clinic stop that is not
    # one to three digits or capital letters, or a service type with a "^".
    # A row with no service type or level raises Client::RpcError.
    def em_service_levels(clinic_stop: nil, service_type: nil)
      raise ArgumentError, "clinic_stop must be one to three digits or capital letters" unless clinic_stop.nil? || clinic_stop.to_s.match?(/\A[0-9A-Z]{1,3}\z/)
      raise ArgumentError, "service_type must not contain ^" if service_type.to_s.include?("^")

      DataMapper.em_service_levels.lines!(clinic_stop.to_s, service_type.to_s).map do |line|
        type_ien, type, levels, level, codes = line.split("^", -1)
        level_iens = levels.to_s.split(";")
        unless positive_id?(type_ien) && !level_iens.empty? && level_iens.all? { |l| positive_id?(l) }
          raise Client::RpcError, "BGOVEM GETSL answered #{line.inspect}"
        end

        { service_type_ien: type_ien.to_i, service_type: type.to_s, level_iens: level_iens.map(&:to_i), level: level.to_s,
          codes: codes.to_i }
      end
    end
    shape :em_service_levels, resource: "procedures", verb: "GET", path: "/procedures/em-service-levels"

    # The E&M codes of service levels, as VueCentric's E&M component lists
    # them to pick from: BGOVEM GETDATA (GETDATA^BGOVEM), in CIAV VUECENTRIC.
    #
    #   em_codes(6, [1, 2])
    #   => [{ cpt_code: nil, description: nil, history_and_exam: "MEDICALLY APPROPRIATE",
    #         decision_making: "STRAIGHTFORWARD", time: "15 MINUTES", age: nil, patient_type: "NEW",
    #         appointment_time: nil, cpt_ien: 99202 }, ...]
    #
    # Each HISTEXAM (#90362.2511) entry of each level (em_service_levels'
    # level_iens), in level order (BGOVEM.m:60-96): the CPT (#81) code and
    # its description, the HISTEXAM (.01), COMPLEXITY (.02) and APPTIME
    # (.03), external, the age range shown, the level's PTTYPE (.01:
    # NEW, ESTABLISHED, BOTH), the time a timed code counts, and the CPT
    # pointer. A CPT the build's CPT file does not hold leaves its code and
    # description nil. With +dfn+, only the codes whose age range admits
    # the patient's age (PATIENT #2 .03). The routine skips an inactive CPT
    # by the encounter in the VueCentric session's context; a session that
    # sets none, as the gem's, is not screened by date. The column header
    # the routine writes first is not returned. nil, with nothing sent, for
    # a service type, level or patient id that is not a positive integer,
    # or no level. A reply without the header, or a row without a CPT
    # pointer, raises Client::RpcError.
    def em_codes(service_type_ien, level_iens, dfn: nil)
      levels = Array(level_iens).map(&:to_s)
      return nil unless positive_id?(service_type_ien) && !levels.empty? && levels.all? { |l| positive_id?(l) }
      return nil unless dfn.nil? || positive_id?(dfn)

      header, *rows = DataMapper.em_codes.lines!([ service_type_ien, *levels ].join(";"), dfn.to_s)
      raise Client::RpcError, "BGOVEM GETDATA answered no column header: #{header.inspect}" unless header.to_s.start_with?("8^CPT^")

      rows.map { |line| em_code(line) }
    end
    shape :em_codes, resource: "procedures", verb: "GET", path: "/procedures/service_types/{service_type_ien}/em-codes"

    # The option that carries BEHOENPC SAVE, BGOVCPT GET and DDR GETS ENTRY
    # DATA on the pinned build (the context CIA sign-on binds).
    CONTEXT = "CIAV VUECENTRIC"
    VISIT_FILE = "9000010"

    private

    # The PCC list SAVE^BEHOENPC reads: HDR piece 4 is
    # location;date;category;visit IEN (HDR^BEHOENPC); CPT piece 7 is the
    # quantity (CPT^BEHOENPC).
    def encounter_lines(dfn, visit_ien, visit, cpt_code, quantity)
      {
        1 => "HDR^0^^#{visit['.22']};#{visit['.01']};#{visit['.07']};#{visit_ien}",
        2 => "VST^PT^#{dfn}",
        3 => "CPT+^#{cpt_code}^^^^^#{quantity.to_i}"
      }
    end

    # VISIT .01 (date), .05 (patient), .07 (category), .22 (location),
    # internal, or nil when the visit is not on file or the read failed.
    def visit_fields(visit_ien)
      entry = DdrFileman.gets_entry(file: VISIT_FILE, iens: "#{visit_ien},", fields: ".01;.05;.07;.22", flags: "I")
      return nil if entry.nil? || entry[:error] || entry[:malformed] || entry[:fields].empty?

      entry[:fields].transform_values { |f| f[:internal].to_s }
    end

    # $$FMTDATE^BGOUTL writes the visit date as MM/DD/YYYY (BGOUTL.m:373-377).
    def visit_date(value)
      Date.strptime(value.to_s, "%m/%d/%Y")
    rescue Date::Error
      nil
    end

    # The pieces of a GETDATA^BGOVEM row, in order (BGOVEM.m:94-95).
    EM_CODE_FIELDS = %i[cpt_code description history_and_exam decision_making time age patient_type
                        appointment_time cpt_ien].freeze

    def em_code(line)
      code = EM_CODE_FIELDS.zip(line.split("^", -1)).to_h { |name, piece| [ name, piece.to_s.empty? ? nil : piece ] }
      raise Client::RpcError, "BGOVEM GETDATA answered a row without a CPT pointer: #{line.inspect}" unless positive_id?(code[:cpt_ien])

      code.merge(cpt_ien: code[:cpt_ien].to_i)
    end

    def positive_id?(value) = value.to_s.match?(/\A[1-9]\d*\z/)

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
