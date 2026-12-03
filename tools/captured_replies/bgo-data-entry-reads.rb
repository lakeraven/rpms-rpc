# frozen_string_literal: true

require "rpms_rpc/api/chief_complaint"
require "rpms_rpc/api/problem"
require "rpms_rpc/api/pov"
require "rpms_rpc/api/encounter"
require "rpms_rpc/api/procedure"

# The reads VueCentric's BGO components make as a provider enters a visit's
# problems, purposes of visit, chief complaint and E&M level (BGOCC GETPL,
# BGOPROB NEXTID, BGOASLK CHKASM, BGOPROB GET CLASS, BGOPROB2 MAP, BGOSNLK
# SUBSET, BGOVPOV1 QUALLK and FRAC, BGOVPOV2 INJURY, BGOUTL VCLN, BGOVEM GETSL
# and GETDATA, each in CIAV VUECENTRIC), recorded as flows through the gem as
# the provider test role. DEMO,PATIENT ONE (DFN 4) has four problems and
# visit 7 at DEMO PRIMARY CARE (stop code 13) and visit 4, historical, at no
# clinic; DEMO,PATIENT TWO (DFN 99902) has visit 1 and visit 13 at DEMO IHS
# CLINIC (stop code 28). The SNOMED CT ids are the local BSTS cache's: 301485011
# Asthma (a description in EHR IPL ASTHMA DXS), 364617014 Child examination
# (in EHR IPL PROMPT ABN FINDINGS), 71620000 Fracture of femur, 72627004 Graft
# rejection (ICD-10 T86.91), 44054006 Type 2 diabetes mellitus (E11.9),
# 421092003 Allergy. DFN 999999999 is a patient not on file. Reads only.
# rpms-rpc#957.
R = RpmsRpc
CAPTURE = {
  rpc: "BGOCC GETPL", entry_point: "GETPL^BGOCC",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair; DUZ 206)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  note: "Synthetic demo data of the release; every flow is a read.",
  flows: {
    "pick_list_symptoms" => { about: "ChiefComplaint.pick_list(:symptom)", run: -> { R::ChiefComplaint.pick_list(:symptom) } },
    "pick_list_requests" => { about: "ChiefComplaint.pick_list(:request)", run: -> { R::ChiefComplaint.pick_list(:request) } },
    "pick_list_none" => { about: "ChiefComplaint.pick_list(:disease), a type with no entry",
                          run: -> { R::ChiefComplaint.pick_list(:disease) } },
    "next_id" => { about: "Problem.next_id(4)", run: -> { R::Problem.next_id(4) } },
    "next_id_not_on_file" => { about: "Problem.next_id(999999999)", run: -> { R::Problem.next_id(999_999_999) } },
    "asthma_code" => { about: "Problem.asthma_code?(\"J45.909\")", run: -> { R::Problem.asthma_code?("J45.909") } },
    "asthma_code_other" => { about: "Problem.asthma_code?(\"I10\")", run: -> { R::Problem.asthma_code?("I10") } },
    "asthma_code_description" => { about: "Problem.asthma_code?(nil, description_id: \"301485011\")",
                                   run: -> { R::Problem.asthma_code?(nil, description_id: "301485011") } },
    "asthma_classes" => { about: "Problem.asthma_classes(\"J45.909\")", run: -> { R::Problem.asthma_classes("J45.909") } },
    "asthma_classes_other" => { about: "Problem.asthma_classes(\"I10\")", run: -> { R::Problem.asthma_classes("I10") } },
    "map_advice" => { about: "Problem.map_advice([\"421092003\", \"44054006\"])",
                      run: -> { R::Problem.map_advice(%w[421092003 44054006]) } },
    "subset_terms" => { about: "Problem.subset_terms(\"EHR IPL ASTHMA DXS\")", run: -> { R::Problem.subset_terms("EHR IPL ASTHMA DXS") } },
    "subset_terms_none" => { about: "Problem.subset_terms(\"NO SUCH SUBSET\")", run: -> { R::Problem.subset_terms("NO SUCH SUBSET") } },
    "normal_abnormal" => { about: "Pov.normal_abnormal_qualifier?(\"364617014\")",
                           run: -> { R::Pov.normal_abnormal_qualifier?("364617014") } },
    "normal_abnormal_other" => { about: "Pov.normal_abnormal_qualifier?(\"301485011\")",
                                 run: -> { R::Pov.normal_abnormal_qualifier?("301485011") } },
    "fracture_healing" => { about: "Pov.fracture_healing(\"71620000\")", run: -> { R::Pov.fracture_healing("71620000") } },
    "fracture_healing_none" => { about: "Pov.fracture_healing(\"44054006\")", run: -> { R::Pov.fracture_healing("44054006") } },
    "injury" => { about: "Pov.injury?(4, 7, \"72627004\")", run: -> { R::Pov.injury?(4, 7, "72627004") } },
    "injury_other" => { about: "Pov.injury?(4, 7, \"44054006\")", run: -> { R::Pov.injury?(4, 7, "44054006") } },
    "injury_another_patients_visit" => { about: "Pov.injury?(4, 1, \"72627004\"), visit 1 is DFN 99902's",
                                         run: -> { R::Pov.injury?(4, 1, "72627004") } },
    "clinic_stop" => { about: "Encounter.clinic_stop(4, 7)", run: -> { R::Encounter.clinic_stop(4, 7) } },
    "clinic_stop_other" => { about: "Encounter.clinic_stop(99902, 13)", run: -> { R::Encounter.clinic_stop(99_902, 13) } },
    "clinic_stop_no_clinic" => { about: "Encounter.clinic_stop(4, 4), a historical visit at no clinic",
                                 run: -> { R::Encounter.clinic_stop(4, 4) } },
    "clinic_stop_another_patients_visit" => { about: "Encounter.clinic_stop(4, 1), visit 1 is DFN 99902's",
                                              run: -> { R::Encounter.clinic_stop(4, 1) } },
    "em_levels_outpatient" => { about: "Procedure.em_service_levels(clinic_stop: \"01\")",
                                run: -> { R::Procedure.em_service_levels(clinic_stop: "01") } },
    "em_levels_inpatient" => { about: "Procedure.em_service_levels, no clinic stop", run: -> { R::Procedure.em_service_levels } },
    "em_codes" => { about: "Procedure.em_codes(6, [1, 2])", run: -> { R::Procedure.em_codes(6, [ 1, 2 ]) } },
    "em_codes_preventive" => { about: "Procedure.em_codes(6, [3])", run: -> { R::Procedure.em_codes(6, [ 3 ]) } },
    "em_codes_for_a_patient" => { about: "Procedure.em_codes(6, [3], dfn: 99902)",
                                  run: -> { R::Procedure.em_codes(6, [ 3 ], dfn: 99_902) } }
  }
}.freeze
