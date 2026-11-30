# frozen_string_literal: true

require "rpms_rpc/api/problem"

# ORQQPL DETAIL (DETAIL^ORQQPL) through Problem.details, as the clinician
# PROVIDER,TEST, on the seeded problem 4 (PROBLEM #9000011, DEMO,PATIENT
# ONE, DFN 4) asked for its own patient and for DEMO,PATIENT TWO (DFN
# 99902), and a problem not on file.
# details lists the patient's problems first (ORQQPL LIST) and reads only
# one on that list. Nothing is filed. rpms-rpc#821, #919.
Problem = RpmsRpc::Problem

CAPTURE = {
  rpc: "ORQQPL DETAIL", entry_point: "DETAIL^ORQQPL",
  signed_on_as: "PROVIDER,TEST (PROV123, a published demo pair; DUZ 200)",
  access: "PROV123", verify: "PROV123!!",
  note: "Run on a throwaway container; every call reads.",
  flows: {
    "details_seed" => { about: "details of problem 4 for its patient, DFN 4", run: -> { Problem.details(4, 4) } },
    "details_another_patients" => { about: "details of problem 4 for DFN 99902, not on DFN 99902's list",
                                    run: -> { Problem.details(99_902, 4) } },
    "details_unknown" => { about: "details of problem 999999999, on no list", run: -> { Problem.details(4, 999_999_999) } }
  }
}.freeze
