# frozen_string_literal: true

require "rpms_rpc/api/consult"

# The consult dialog's reads VueCentric makes (ORQQCN DETAIL, ORQQCN SVC
# W/SYNONYMS, ORQQCN PROVDX, ORQQCN2 GET PREREQUISITE, ORQQCN UNRESOLVED,
# each in OR CPRS GUI CHART), recorded as flows as the provider test role on
# the demo image: DFN 99902's seeded CARDIOLOGY request as text, and the
# same request asked for under ALPHA,AVERY (DFN 990051), who has none; the
# service tree for ordering with synonyms, for display without them, from a
# tracking-only service, and from a service not on file; the provisional
# diagnosis prompt of a service that sets one, of one that sets none, and
# of a service not on file; a service's prerequisites; and whether the
# provider has an unresolved request to complete for each patient. Reads
# only. rpms-rpc#957.
CAPTURE = {
  rpc: "ORQQCN DETAIL", entry_point: "DETAIL^ORQQCN",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  note: "Synthetic demo data; every flow is a read.",
  flows: {
    "text" => { about: "Consult.fetch_text(99902, 1)", run: -> { RpmsRpc::Consult.fetch_text(99_902, 1) } },
    "text_other_patient" => { about: "Consult.fetch_text(990051, 1), a request of another patient",
                              run: -> { RpmsRpc::Consult.fetch_text(990_051, 1) } },
    "services" => { about: "Consult.services", run: -> { RpmsRpc::Consult.services } },
    "services_for_display" => { about: "Consult.services(purpose: :display, synonyms: false)",
                                run: -> { RpmsRpc::Consult.services(purpose: :display, synonyms: false) } },
    "services_tracking_only" => { about: "Consult.services(start_ien: 2)", run: -> { RpmsRpc::Consult.services(start_ien: 2) } },
    "services_missing" => { about: "Consult.services(start_ien: 999)", run: -> { RpmsRpc::Consult.services(start_ien: 999) } },
    "provisional_prompt_set" => { about: "Consult.provisional_diagnosis_prompt(3)", run: -> { RpmsRpc::Consult.provisional_diagnosis_prompt(3) } },
    "provisional_prompt_unset" => { about: "Consult.provisional_diagnosis_prompt(4)", run: -> { RpmsRpc::Consult.provisional_diagnosis_prompt(4) } },
    "provisional_prompt_missing" => { about: "Consult.provisional_diagnosis_prompt(999)",
                                      run: -> { RpmsRpc::Consult.provisional_diagnosis_prompt(999) } },
    "prerequisites_none" => { about: "Consult.prerequisites(99902, 4)", run: -> { RpmsRpc::Consult.prerequisites(99_902, 4) } },
    "unresolved" => { about: "Consult.unresolved(99902)", run: -> { RpmsRpc::Consult.unresolved(99_902) } },
    "unresolved_no_requests" => { about: "Consult.unresolved(990051)", run: -> { RpmsRpc::Consult.unresolved(990_051) } }
  }
}.freeze
