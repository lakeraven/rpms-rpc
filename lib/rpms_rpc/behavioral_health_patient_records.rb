# frozen_string_literal: true

require_relative "mappings"
require_relative "mappings/amhg_case_management"
require_relative "mappings/amhg_groups"
require_relative "mappings/amhg_intake"
require_relative "context_scope"
require_relative "api/behavioral_health/wire"

module RpmsRpc
  module BehavioralHealth
    # Whose behavioral health record an id names, for the reads that take a
    # record id alone (rpms-rpc#919): the visit tabs, the record displays,
    # the treatment plan, suicide form, case and group reads. Each read takes
    # the patient too and asks here first, through the patient's own list
    # under AMHGRPC, the option the reads themselves run under:
    #
    #   visit?           AMHG GET VISITS (VISITL^AMHGD), every date
    #   treatment_plan?  AMHG GET TREATMENT PLANS (TPL^AMHGD), every date
    #   suicide_form?    AMHG GET SUICIDE FORMS (SFL^AMHGD), every date
    #   case?            AMHG GET CASE DATES (CML^AMHGD), every date
    #   intake?          AMHG GET INTAKE DOCUMENTS (INT^AMHGDINT), each program
    #   group?           AMHG GET GROUP PATIENTS (PAT^AMHGDGP): the group's own patients
    #   pcc_problem?     AMHG GET PCC PROBLEM LIST (PLIST^AMHGBPL), active and inactive
    #
    # The lists answer only the records the signed-on user may see, so a read
    # answers a record only when it is both the patient's and visible to the user.
    module PatientRecords
      extend self
      extend Wire

      # Every date the lists take: FileMan 1900-01-01 through 2200-12-31.
      FROM = "2000101"
      TO = "5001231"

      # PROGRAM (#9002011.13 .05): INT^AMHGDINT lists an intake with a program
      # only when the program asked for is its own (AMHGDINT.m:31), so each is asked.
      INTAKE_PROGRAMS = [ "MENTAL HEALTH", "SOCIAL SERVICES", "OTHER", "CHEMICAL DEPENDENCY" ].freeze

      # The block's answer when +ien+ names one of +dfn+'s records of +kind+
      # (:visit?, :treatment_plan?, ...), else +refused+ (nil by default). The
      # check and the read run in one AMHGRPC scope. A DFN or IEN that is not
      # a positive integer answers +refused+ with nothing sent.
      def bound(kind, dfn, ien, refused: nil)
        return refused unless ids?(dfn, ien)

        ContextScope.scoped(RpmsRpc.client, CONTEXT) do
          public_send(kind, dfn, ien) ? yield : refused
        end
      end

      def visit?(dfn, ien) = listed?(rows(:amhg_visit_list, FROM, TO, dfn), ien)
      def treatment_plan?(dfn, ien) = listed?(rows(:amhg_treatment_plan_list, FROM, TO, dfn), ien)
      def suicide_form?(dfn, ien) = listed?(rows(:amhg_suicide_form_list, FROM, TO, dfn), ien)
      def case?(dfn, ien) = listed?(rows(:amhg_case_dates, FROM, TO, dfn), ien)
      def pcc_problem?(dfn, ien) = listed?(rows(:amhg_pcc_problems, dfn, "A"), ien)

      # Initial intakes and the updates under each (INT^AMHGDINT), with no
      # date bound: its dates compare directly and a blank skips the bound.
      def intake?(dfn, ien)
        INTAKE_PROGRAMS.any? { |program| listed?(rows(:amhg_intake_documents, dfn, program, "", ""), ien) }
      end

      # A group names its patients in its own multiple (^AMHGROUP(ien,51)).
      def group?(dfn, ien) = on_group?(rows(:amhg_group_patients, ien), dfn)

      # Whether the group patient rows name the DFN.
      def on_group?(patients, dfn) = patients.any? { |row| row[:patient_ien].to_s == dfn.to_i.to_s }

      # Whether every value is a positive integer, as an Integer or digits.
      def ids?(*values) = values.all? { |value| positive?(value) }

      private

      def listed?(rows, ien) = rows.any? { |row| row[:ien].to_s == ien.to_i.to_s }

      def positive?(value)
        text = value.is_a?(Integer) ? value.to_s : value
        text.is_a?(String) && text.match?(/\A\d+\z/) && text.to_i.positive?
      end
    end
  end
end
