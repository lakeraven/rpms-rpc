# frozen_string_literal: true

require "rpms_rpc/api/problem"
require "rpms_rpc/api/reminders"

# The integrated problem list's reads (BGOPROB, under CIAV VUECENTRIC; ADR
# 0011) and the clinical reminder reads VueCentric makes on the Cover Sheet and
# in the reminder dialog (ORQQPXRM), recorded as flows as the provider test
# role on the demo image: DEMO,PATIENT ONE's (DFN 4) problems, DEMO,PATIENT
# TWO's (DFN 99902) cover-sheet reminders and categories, the Demo Tobacco
# Education reminder's education finding and the IHS-INFLUENZA IMMUNIZATION
# reminder's web sites. Reads only. rpms-rpc#957.
CAPTURE = {
  rpc: "BGOPROB GET", entry_point: "GET^BGOPROB",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  note: "Synthetic demo data; every flow is a read.",
  flows: {
    "problems" => { about: "Problem.integrated(4)", run: -> { RpmsRpc::Problem.integrated(4) } },
    "problems_coded_active" => { about: "Problem.coded_active(4)", run: -> { RpmsRpc::Problem.coded_active(4) } },
    "problem_entry" => { about: "Problem.integrated_entry(4, 3)", run: -> { RpmsRpc::Problem.integrated_entry(4, 3) } },
    "problem_entry_another_patients" => { about: "Problem.integrated_entry(99902, 3): problem 3 is DFN 4's",
                                          run: -> { RpmsRpc::Problem.integrated_entry(99_902, 3) } },
    "reminders_unevaluated" => { about: "Reminders.unevaluated(99902)", run: -> { RpmsRpc::Reminders.unevaluated(99_902) } },
    "reminder_categories" => { about: "Reminders.categories(99902)", run: -> { RpmsRpc::Reminders.categories(99_902) } },
    "reminder_education" => { about: "Reminders.education_topics(369)", run: -> { RpmsRpc::Reminders.education_topics(369) } },
    "reminder_web" => { about: "Reminders.web_references(9)", run: -> { RpmsRpc::Reminders.web_references(9) } }
  }
}.freeze
