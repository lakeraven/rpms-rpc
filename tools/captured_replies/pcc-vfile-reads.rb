# frozen_string_literal: true

require "rpms_rpc/api/chief_complaint"
require "rpms_rpc/api/encounter"
require "rpms_rpc/api/exam_component"
require "rpms_rpc/api/health_factor"
require "rpms_rpc/api/patient_education"
require "rpms_rpc/api/pov"
require "rpms_rpc/api/procedure"

# The PCC V-file reads VueCentric's encounter components make (BGO, under CIAV
# VUECENTRIC; ADR 0011), recorded as flows as the provider test role on the
# demo image's seeded data: DEMO,PATIENT ONE (DFN 4) has a purpose of visit,
# an exam, education, a health factor, a procedure and, on visit 4, an
# activity time; visit 2's education names a problem. Setup opens an
# ambulatory visit for DEMO,PATIENT TWO (DFN 99902) and records a chief
# complaint on it, as test/live/chief_complaint_live_test.rb does. Each
# visit read takes the patient and reads only that patient's visit; the
# *_another_patients flows ask for another patient's visit (rpms-rpc#919).
# rpms-rpc#957.
PCC_STATE = {}

CAPTURE = {
  rpc: "BGOVPOV RECENT", entry_point: "RECENT^BGOVPOV",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  setup: lambda { |client|
    RpmsRpc.configure { |cfg| cfg.client = client }
    now = RpmsRpc::FilemanDateParser.parse_datetime(Array(client.call_rpc("ORWU DT", "NOW")).first.to_s)
    at = RpmsRpc::FilemanDateParser.format_datetime(Time.new(now.year - 1, now.month, now.day, 10, 0))
    made = RpmsRpc::Encounter.create(99_902, location_ien: 6, datetime: at, service_category: "A", create: 1)
    raise "Encounter.create answered #{made.inspect}" unless made[:success]

    filed = RpmsRpc::ChiefComplaint.record(made[:visit_ien], "Cough for 3 days")
    raise "ChiefComplaint.record answered #{filed.inspect}" unless filed[:success]

    RpmsRpc.reset!
    PCC_STATE[:visit] = made[:visit_ien]
    { visit: made[:visit_ien] }
  },
  note: "Synthetic demo data; every flow is a read. Setup opens one ambulatory visit for DFN 99902 (Encounter.create) " \
        "and records a chief complaint on it (ChiefComplaint.record).",
  flows: {
    "pov_recent" => { about: "Pov.for_patient(4)", run: -> { RpmsRpc::Pov.for_patient(4) } },
    "pov_visit" => { about: "Pov.for_visit(4, 4)", run: -> { RpmsRpc::Pov.for_visit(4, 4) } },
    "pov_visit_another_patients" => { about: "Pov.for_visit(99902, 4): visit 4 is DFN 4's",
                                      run: -> { RpmsRpc::Pov.for_visit(99_902, 4) } },
    "exams" => { about: "ExamComponent.for_patient(4)", run: -> { RpmsRpc::ExamComponent.for_patient(4) } },
    "education" => { about: "PatientEducation.for_patient(4)", run: -> { RpmsRpc::PatientEducation.for_patient(4) } },
    "education_problem_linked" => { about: "PatientEducation.problem_linked(4, 2)",
                                    run: -> { RpmsRpc::PatientEducation.problem_linked(4, 2) } },
    "education_problem_linked_another_patients" => { about: "PatientEducation.problem_linked(99902, 2): visit 2 is DFN 4's",
                                                     run: -> { RpmsRpc::PatientEducation.problem_linked(99_902, 2) } },
    "health_factors" => { about: "HealthFactor.for_patient(4)", run: -> { RpmsRpc::HealthFactor.for_patient(4) } },
    "procedures" => { about: "Procedure.for_patient(4)", run: -> { RpmsRpc::Procedure.for_patient(4) } },
    "activity_time" => { about: "Encounter.activity_time(4, 4, 4)", run: -> { RpmsRpc::Encounter.activity_time(4, 4, 4) } },
    "activity_time_another_patients" => { about: "Encounter.activity_time(99902, 4, 4): visit 4 is DFN 4's",
                                          run: -> { RpmsRpc::Encounter.activity_time(99_902, 4, 4) } },
    "chief_complaint" => { about: "ChiefComplaint.for_visit(99902, <the visit setup opened>)",
                           run: -> { RpmsRpc::ChiefComplaint.for_visit(99_902, PCC_STATE.fetch(:visit)) } },
    "chief_complaint_another_patients" => { about: "ChiefComplaint.for_visit(4, <the visit setup opened for DFN 99902>)",
                                            run: -> { RpmsRpc::ChiefComplaint.for_visit(4, PCC_STATE.fetch(:visit)) } }
  }
}.freeze
