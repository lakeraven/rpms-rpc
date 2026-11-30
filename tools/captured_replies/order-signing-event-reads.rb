# frozen_string_literal: true

require "rpms_rpc/api/order"

# The order signing and event reads VueCentric makes (ORDEA DEATEXT, ORDEA
# SIGINFO, ORWORR GETBYIFN, OREVNTX1 ODPTEVID, OREVNTX1 GTEVT, each in OR
# CPRS GUI CHART), recorded as flows as the provider test role on the demo
# image: the site's DEA signing text; the signature dialog's information for
# DEMO,PATIENT TWO (DFN 99902); her seeded prescription (order 4) as its
# current action and as action 1, and the same order asked for under
# DEMO,PATIENT ONE (DFN 4); DFN 4's order 2, delayed until his demo discharge
# (patient event 1), the event itself, and both asked for under DFN 99902,
# whose they are not. Reads only. rpms-rpc#957.
Order = RpmsRpc::Order
CAPTURE = {
  rpc: "ORWORR GETBYIFN", entry_point: "GETBYIFN^ORWORR",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  note: "Synthetic demo data; every flow is a read.",
  flows: {
    "dea_text" => { about: "Order.dea_text", run: -> { Order.dea_text } },
    "dea_signing_info" => { about: "Order.dea_signing_info(99902, 206)", run: -> { Order.dea_signing_info(99_902, 206) } },
    "find" => { about: "Order.find(99902, 4)", run: -> { Order.find(99_902, 4) } },
    "find_action" => { about: "Order.find(99902, \"4;1\")", run: -> { Order.find(99_902, "4;1") } },
    "find_other_patient" => { about: "Order.find(4, 4), an order of another patient", run: -> { Order.find(4, 4) } },
    "patient_event_ien" => { about: "Order.patient_event_ien(4, 2)", run: -> { Order.patient_event_ien(4, 2) } },
    "patient_event_ien_other_patient" => { about: "Order.patient_event_ien(99902, 2), an order of another patient",
                                           run: -> { Order.patient_event_ien(99_902, 2) } },
    "event" => { about: "Order.event(4, 1)", run: -> { Order.event(4, 1) } },
    "event_other_patient" => { about: "Order.event(99902, 1), an event of another patient", run: -> { Order.event(99_902, 1) } }
  }
}.freeze
