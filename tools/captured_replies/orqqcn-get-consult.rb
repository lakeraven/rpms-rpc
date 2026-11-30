# frozen_string_literal: true

require "rpms_rpc/api/consult"

# ORQQCN LIST then ORQQCN GET CONSULT or ORQQCN CANEDIT, as RpmsRpc::Consult.find
# and .resubmittable send them (the patient's requests, then the request by its
# IEN), recorded as flows as the provider test role on the demo image.
# rpms-rpc#919.
CAPTURE = {
  rpc: "ORQQCN GET CONSULT", entry_point: "GETCSLT^ORQQCN1",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!",
  note: "Reads only. The demo build files one request, consult 1, for DEMO,PATIENT TWO (DFN 99902); " \
        "DEMO,PATIENT ONE (DFN 4) has none.",
  flows: {
    "find_own" => { about: "find(99902, 1): the patient's own request, on its list",
                    run: -> { RpmsRpc::Consult.find(99_902, 1) } },
    "find_another_patients" => { about: "find(4, 1): patient 4 and patient 99902's request, not on patient 4's list",
                                 run: -> { RpmsRpc::Consult.find(4, 1) } },
    "find_not_listed" => { about: "find(99902, 999999): an IEN the patient's list does not give",
                           run: -> { RpmsRpc::Consult.find(99_902, 999_999) } },
    "resubmittable_own" => { about: "resubmittable(99902, 1): the patient's own request, on its list",
                             run: -> { RpmsRpc::Consult.resubmittable(99_902, 1) } },
    "resubmittable_another_patients" => { about: "resubmittable(4, 1): patient 99902's request, not on patient 4's list",
                                          run: -> { RpmsRpc::Consult.resubmittable(4, 1) } },
    "resubmittable_not_listed" => { about: "resubmittable(99902, 999999): an IEN the patient's list does not give",
                                    run: -> { RpmsRpc::Consult.resubmittable(99_902, 999_999) } }
  }
}.freeze
