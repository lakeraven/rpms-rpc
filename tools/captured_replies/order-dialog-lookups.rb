# frozen_string_literal: true

require "rpms_rpc/api/order"
require "rpms_rpc/api/medication"

# The lookups VueCentric's order dialogs make as they open (OREVNTX1 DLGIEN,
# ORIMO ISIVQO, ORWDPS1 SCHALL, each in OR CPRS GUI CHART), recorded as flows
# as the provider test role on the demo image: the unit dose and outpatient
# medication dialogs, a dialog name and an IEN not on file, and the schedules
# for DFN 99902. Reads only. rpms-rpc#957.
CAPTURE = {
  rpc: "OREVNTX1 DLGIEN", entry_point: "DLGIEN^OREVNTX1",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  note: "Synthetic demo data; every flow is a read.",
  flows: {
    "dialog_unit_dose" => { about: "Order.dialog_ien(\"PSJ OR PAT OE\")", run: -> { RpmsRpc::Order.dialog_ien("PSJ OR PAT OE") } },
    "dialog_missing" => { about: "Order.dialog_ien(\"NO SUCH DIALOG\")", run: -> { RpmsRpc::Order.dialog_ien("NO SUCH DIALOG") } },
    "iv_not_a_quick_order" => { about: "Order.iv_quick_order?(129)", run: -> { RpmsRpc::Order.iv_quick_order?(129) } },
    "iv_missing" => { about: "Order.iv_quick_order?(999999)", run: -> { RpmsRpc::Order.iv_quick_order?(999_999) } },
    "schedules" => { about: "Medication.schedules(99902)", run: -> { RpmsRpc::Medication.schedules(99_902) } }
  }
}.freeze
