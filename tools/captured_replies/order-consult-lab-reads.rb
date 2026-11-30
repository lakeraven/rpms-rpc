# frozen_string_literal: true

require "rpms_rpc/api/consult"
require "rpms_rpc/api/lab"
require "rpms_rpc/api/order"

# The Orders tab's, the Consults tab's and the Labs tab's reads VueCentric
# makes that had no captured reply, recorded as flows as the provider test
# role on the demo image: DEMO,PATIENT ONE's (DFN 4) delayed discharge, its
# orders and the clinical indications its coded problems give, DEMO,PATIENT
# TWO's (DFN 99902) CARDIOLOGY request, and the range of lab results the demo
# image files for DFN 990015. Reads only. rpms-rpc#957.
CAPTURE = {
  rpc: "OREVNTX PAT", entry_point: "PAT^OREVNTX",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  note: "Synthetic demo data; every flow is a read.",
  flows: {
    "delayed_events" => { about: "Order.delayed_events(4)", run: -> { RpmsRpc::Order.delayed_events(4) } },
    "order_summaries" => { about: "Order.summaries(4, [1, 2])", run: -> { RpmsRpc::Order.summaries(4, [ 1, 2 ]) } },
    "order_not_on_file" => { about: "Order.summaries(4, [999999999]): on no list",
                             run: -> { RpmsRpc::Order.summaries(4, [ 999_999_999 ]) } },
    "order_summaries_another_patients" => { about: "Order.summaries(99902, [1]): order 1 is DFN 4's",
                                            run: -> { RpmsRpc::Order.summaries(99_902, [ 1 ]) } },
    "clinical_indications" => { about: "Order.clinical_indications(4)", run: -> { RpmsRpc::Order.clinical_indications(4) } },
    "consult_list" => { about: "Consult.for_patient(99902)", run: -> { RpmsRpc::Consult.for_patient(99_902) } },
    "consult_resubmittable" => { about: "Consult.resubmittable(1)", run: -> { RpmsRpc::Consult.resubmittable(1) } },
    "lab_result_range" => { about: "Lab.result_date_range(990015)", run: -> { RpmsRpc::Lab.result_date_range(990_015) } }
  }
}.freeze
