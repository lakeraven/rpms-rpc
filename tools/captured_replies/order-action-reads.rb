# frozen_string_literal: true

require "rpms_rpc/api/order"
require "rpms_rpc/api/medication"

# The order action reads VueCentric makes (ORWDXA VALID, ORWD1 SIG4ONE,
# ORWDXA DCREQIEN and ORWDPS32 DRUGMSG, each in OR CPRS GUI CHART), recorded
# as flows as the provider test role on the IRIS release: whether DEMO,PATIENT
# TWO's (DFN 99902) seeded prescription (order 4) may be discontinued and
# released from hold, and whether it requires a signature, each also asked
# under DEMO,PATIENT ONE (DFN 4), whose order it is not; the discontinue
# reason Requesting Physician Cancelled; and the messages of the first DRUG
# (#50) on file. Reads only. rpms-rpc#957.
Order = RpmsRpc::Order
Medication = RpmsRpc::Medication
CAPTURE = {
  rpc: "ORWDXA VALID", entry_point: "VALID^ORWDXA",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  note: "Synthetic demo data; every flow is a read. IRIS for Health 2022.1.3, the licensed standup of the release, IRIS.DAT sha256 " \
        "ea6d0176e0ba17d16d970b319dea90ba021a09d79637beb45a88715c214ccfa4.",
  flows: {
    "action_valid" => { about: "Order.action_validity(99902, 4, :discontinue, 206)",
                        run: -> { Order.action_validity(99_902, 4, :discontinue, 206) } },
    "action_refused" => { about: "Order.action_validity(99902, \"4;2\", :release_hold, 206)",
                          run: -> { Order.action_validity(99_902, "4;2", :release_hold, 206) } },
    "action_other_patient" => { about: "Order.action_validity(4, 4, :discontinue, 206), an order of another patient",
                                run: -> { Order.action_validity(4, 4, :discontinue, 206) } },
    "signature_required" => { about: "Order.signature_required?(99902, 4)", run: -> { Order.signature_required?(99_902, 4) } },
    "signature_other_patient" => { about: "Order.signature_required?(4, 4), an order of another patient",
                                   run: -> { Order.signature_required?(4, 4) } },
    "cancelled_reason" => { about: "Order.requesting_physician_cancelled_reason_ien",
                            run: -> { Order.requesting_physician_cancelled_reason_ien } },
    "drug_message" => { about: "Medication.drug_message(1)", run: -> { Medication.drug_message(1) } }
  }
}.freeze
