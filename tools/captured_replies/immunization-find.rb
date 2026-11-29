# frozen_string_literal: true

require "rpms_rpc/api/immunization"

# BGOVIMM GET, as RpmsRpc::Immunization.find sends it (the patient's own
# history, which find picks the dose from), recorded as flows as the provider
# test role on the demo image. rpms-rpc#919.
CAPTURE = {
  rpc: "BGOVIMM GET", entry_point: "GET^BGOVIMM",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!",
  note: "Reads only. The demo build files two V IMMUNIZATIONs, 1 and 2, for DEMO,PATIENT ONE (DFN 4); " \
        "DEMO,PATIENT TWO (DFN 99902) has none.",
  flows: {
    "find_own" => { about: "find(4, 1): the patient's own dose, on its history",
                    run: -> { RpmsRpc::Immunization.find(4, 1) } },
    "find_another_patients" => { about: "find(99902, 1): patient 99902 and patient 4's dose, not on patient 99902's history",
                                 run: -> { RpmsRpc::Immunization.find(99_902, 1) } }
  }
}.freeze
