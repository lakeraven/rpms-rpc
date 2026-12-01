# frozen_string_literal: true

require "rpms_rpc/api/exam_component"
require "rpms_rpc/api/health_factor"
require "rpms_rpc/api/patient_education"

# The lists VueCentric's PCC data entry components offer (BGOVEXAM GETTYPES,
# BGOVEXAM GETRSLTS, BGOVHF GETTYPES, BGOVPED GETNAME and BGOVPED2 TOPIC, each
# in CIAV VUECENTRIC), recorded as flows as the provider test role on the IRIS
# release: the exam types offered for entry; the results allowed for DIABETIC
# EYE EXAM (EXAM 3) and for an exam not on file; the health factors offered,
# all and the learning ones only; the category of EDUCATION TOPICS entry 1 and
# of a topic not on file; and the problem list's education subtopics. Reads
# only. rpms-rpc#957.
ExamComponent = RpmsRpc::ExamComponent
HealthFactor = RpmsRpc::HealthFactor
PatientEducation = RpmsRpc::PatientEducation
CAPTURE = {
  rpc: "BGOVEXAM GETTYPES", entry_point: "GETTYPES^BGOVEXAM",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  note: "Synthetic demo data; every flow is a read. IRIS for Health 2022.1.3, the licensed standup of the release, IRIS.DAT sha256 " \
        "ea6d0176e0ba17d16d970b319dea90ba021a09d79637beb45a88715c214ccfa4.",
  flows: {
    "exam_entry_types" => { about: "ExamComponent.entry_types", run: -> { ExamComponent.entry_types } },
    "exam_results" => { about: "ExamComponent.results(3), DIABETIC EYE EXAM", run: -> { ExamComponent.results(3) } },
    "exam_results_not_on_file" => { about: "ExamComponent.results(99999), an exam not on file",
                                    run: -> { ExamComponent.results(99_999) } },
    "health_factor_entry_types" => { about: "HealthFactor.entry_types", run: -> { HealthFactor.entry_types } },
    "health_factor_learning_types" => { about: "HealthFactor.entry_types(learning_only: true)",
                                        run: -> { HealthFactor.entry_types(learning_only: true) } },
    "topic_category" => { about: "PatientEducation.topic_category(1)", run: -> { PatientEducation.topic_category(1) } },
    "topic_category_not_on_file" => { about: "PatientEducation.topic_category(99999), a topic not on file",
                                      run: -> { PatientEducation.topic_category(99_999) } },
    "problem_subtopics" => { about: "PatientEducation.problem_subtopics", run: -> { PatientEducation.problem_subtopics } }
  }
}.freeze
