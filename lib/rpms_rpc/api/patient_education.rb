# frozen_string_literal: true

require_relative "../shape"
require_relative "../mappings"
require_relative "../patient_visit"

module RpmsRpc
  # The patient education recorded for a patient, as VueCentric's Patient
  # Education component lists it.
  # Underlying RPC: BGOVPED GET (GET^BGOVPED — BGOVPED.m:11).
  module PatientEducation
    extend self
    extend Shape::Declarable

    # V PATIENT ED (#9000010.16) entries, newest first, at most the site's
    # BGO PAT EDU MAX ENTRIES (200 when unset), for the patient or for one
    # of their visits.
    #
    #   for_patient(dfn, visit_ien: nil)
    #     => [{ topic:, visit_date:, level:, provider_name:, group_or_individual:,
    #           minutes:, cpt:, comment:, topic_category:, behavior:,
    #           objective_met:, visit_locked:, location:, ien:, visit_ien:,
    #           topic_ien:, location_ien:, provider_ien:, service_category:,
    #           icd_text:, readiness_to_learn:, icd_code:, entered_date: }, ...]
    #
    # topic is the display name GET^BGOVPED builds (the major topic and the
    # subtopic, "ANEMIA-COMPLICATIONS"); level is the understanding (GOOD,
    # FAIR, ...); the dates are Dates. A -n^text reply raises
    # Client::RpcError rather than reading as "no education".
    def for_patient(dfn, visit_ien: nil)
      return [] if invalid_id?(dfn)
      return [] if !visit_ien.nil? && invalid_id?(visit_ien)

      DataMapper.patient_education.fetch_many!("#{dfn}^#{visit_ien}")
    end
    shape :for_patient, resource: "patient-education", verb: "GET", path: "/patients/{dfn}/patient-education"

    # The education on a visit that is linked to a problem (V PATIENT ED
    # field 1103), as VueCentric's problem-list education pane lists it.
    # Underlying RPC: BGOVPED2 GETPVED (GETPVED^BGOVPED2), one row per
    # entry on the visit's AD index that names a problem:
    #
    #   problem_linked(dfn, visit_ien)
    #     => [{ problem_ien:, topic:, documented_on:, provider_duz:, provider:, ien:,
    #           code:, subtopic:, level:, minutes:, readiness_to_learn:, mnemonic: }, ...]
    #
    # topic is the EDUCATION TOPICS (#9999999.09) name ("Acute
    # bronchitis-EXERCISE"), code and subtopic its two halves; level the
    # understanding; documented_on the event date (MM/DD/YYYY on the wire).
    # A -N^text reply raises Client::RpcError.
    #
    # GETPVED^BGOVPED2 takes the visit alone, so problem_linked takes the
    # patient too and reads only one of the patient's visits
    # (PatientVisit.read, BEHOENCX GETVISIT; rpms-rpc#919). nil for a visit
    # that is not the patient's, with only GETVISIT sent; [], with nothing
    # sent, for a DFN or a visit IEN that is not a positive integer.
    def problem_linked(dfn, visit_ien)
      return [] if invalid_id?(dfn) || invalid_id?(visit_ien)
      return nil unless PatientVisit.read(dfn, visit_ien)

      DataMapper.problem_linked_education.lines!(visit_ien.to_s).map do |line|
        p = line.split("^", -1)
        raise Client::RpcError, "BGOVPED2 GETPVED answered #{line.inspect}" unless p[0].to_s.match?(/\A[1-9]\d*\z/) && p[5].to_s.match?(/\A[1-9]\d*\z/)

        { problem_ien: p[0].to_i, topic: blank(p[1]), documented_on: us_date(p[2]), provider_duz: p[3].to_i.positive? ? p[3].to_i : nil,
          provider: blank(p[4]), ien: p[5].to_i, code: blank(p[6]), subtopic: blank(p[7]), level: blank(p[8]),
          minutes: p[9].to_s.match?(/\A\d+\z/) ? p[9].to_i : nil, readiness_to_learn: blank(p[10]), mnemonic: blank(p[11]) }
      end
    end
    shape :problem_linked, resource: "patient-education", verb: "GET", path: "/patients/{dfn}/patient-education/visits/{visit_ien}/problem-linked"

    # The category the Patient Education component files a topic under:
    # BGOVPED GETNAME (GETNAME^BGOVPED), in CIAV VUECENTRIC.
    #
    #   topic_category(1) => "HYPERTENSION"
    #
    # The name of the EDUCATION TOPICS (#9999999.09) entry's major topic
    # (its mnemonic, .06, looked up in ^AUTTEDMT), else its ICD diagnosis
    # (.04), CPT (.11) or SNOMED CT term (.12); nil when it has none, as for
    # a topic not on file. nil, with nothing sent, for an IEN that is not a
    # positive integer.
    def topic_category(topic_ien)
      return nil if invalid_id?(topic_ien)

      raw = DataMapper.education_topic_category.lines!(topic_ien.to_s)
      raise Client::RpcError, RpmsRpc.sanitize_error("BGOVPED GETNAME answered #{raw.inspect}, not one name") if raw.size > 1

      blank(raw.first.to_s.strip)
    end
    shape :topic_category, resource: "patient-education", verb: "GET", path: "/patient-education/topics/{topic_ien}/category"

    # The education subtopics the problem list offers when education is
    # recorded against a problem: BGOVPED2 TOPIC (TOPIC^BGOVPED2), the BGO
    # PROBLEM EDUCATION parameter's list, in CIAV VUECENTRIC.
    #
    #   problem_subtopics => [{ sequence: 1, name: "DISEASE PROCESS", mnemonic: "DP" }, ...]
    #
    # name is the #9001002.5 entry the parameter names, mnemonic its .02
    # (the subtopic half of an EDUCATION TOPICS name, "HTN-DP"), in the
    # parameter's order; [] when the site lists none. A row whose sequence
    # is not a positive integer raises Client::RpcError.
    def problem_subtopics
      DataMapper.problem_education_subtopics.lines!.map do |line|
        sequence, name, mnemonic = line.split("^", -1)
        raise Client::RpcError, RpmsRpc.sanitize_error("BGOVPED2 TOPIC answered #{line.inspect}, not SEQUENCE^NAME^MNEMONIC") unless sequence.to_s.match?(/\A[1-9]\d*\z/)

        { sequence: sequence.to_i, name: name.to_s, mnemonic: blank(mnemonic.to_s) }
      end
    end
    shape :problem_subtopics, resource: "patient-education", verb: "GET", path: "/patient-education/problem-subtopics"

    private

    def blank(value)
      value.to_s.empty? ? nil : value
    end

    def us_date(value)
      month, day, year = value.to_s.split("/").map { |n| Integer(n, 10, exception: false) }
      return nil unless month && day && year

      Date.new(year, month, day)
    rescue Date::Error
      nil
    end

    def invalid_id?(value)
      value.nil? || !value.to_s.match?(/\A[1-9]\d*\z/)
    end
  end
end
