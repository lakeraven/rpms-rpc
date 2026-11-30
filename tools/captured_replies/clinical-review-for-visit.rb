# frozen_string_literal: true

require "rpms_rpc/api/clinical_review"
require "rpms_rpc/api/encounter"
require "rpms_rpc/fileman_date_parser"

# ClinicalReview.for_visit (BGOVUPD GET, under CIAV VUECENTRIC), recorded as
# flows as the provider test role on the demo image. Setup opens an ambulatory
# visit for DEMO,PATIENT TWO (DFN 99902) and files ALLERGY LIST REVIEWED on it
# (ClinicalReview.record), as test/live/clinical_review_live_test.rb does.
# for_visit takes the patient and reads only that patient's visit (BEHOENCX
# GETVISIT first); for_visit_another_patients asks for the visit as DEMO,PATIENT
# ONE (DFN 4). rpms-rpc#919.
REVIEW_STATE = {}

CAPTURE = {
  rpc: "BGOVUPD GET", entry_point: "GET^BGOVUPD",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  setup: lambda { |client|
    RpmsRpc.configure { |cfg| cfg.client = client }
    now = RpmsRpc::FilemanDateParser.parse_datetime(Array(client.call_rpc("ORWU DT", "NOW")).first.to_s)
    at = RpmsRpc::FilemanDateParser.format_datetime(Time.new(now.year - 1, now.month, now.day, 11, 0))
    made = RpmsRpc::Encounter.create(99_902, location_ien: 6, datetime: at, service_category: "A", create: 1)
    raise "Encounter.create answered #{made.inspect}" unless made[:success]

    filed = RpmsRpc::ClinicalReview.record(99_902, made[:visit_ien])
    raise "ClinicalReview.record answered #{filed.inspect}" unless filed[:success]

    RpmsRpc.reset!
    REVIEW_STATE[:visit] = made[:visit_ien]
    { visit: made[:visit_ien], review: filed[:ien] }
  },
  note: "Synthetic demo data; every flow is a read. Setup opens one ambulatory visit for DFN 99902 (Encounter.create) " \
        "and files ALLERGY LIST REVIEWED on it (ClinicalReview.record).",
  flows: {
    "for_visit" => { about: "ClinicalReview.for_visit(99902, <the visit setup opened>)",
                     run: -> { RpmsRpc::ClinicalReview.for_visit(99_902, REVIEW_STATE.fetch(:visit)) } },
    "for_visit_another_patients" => { about: "ClinicalReview.for_visit(4, <DFN 99902's visit>)",
                                      run: -> { RpmsRpc::ClinicalReview.for_visit(4, REVIEW_STATE.fetch(:visit)) } }
  }
}.freeze
