# frozen_string_literal: true

require "rpms_rpc/api/medication"
require "rpms_rpc/api/order"

# The checks VueCentric's medication dialog makes while a provider writes a
# prescription (ORWDPS32 VALSCH, ORWDPS32 VALQTY, ORWDPS32 AUTH, ORWDPS1
# FAILDEA, ORWDPS2 MAXREF, ORWDXA ISACTOI, each in OR CPRS GUI CHART),
# recorded as flows as the provider test role on the demo image: the aspirin
# orderable item (1521) and its dispense drug (32) for DFN 99902, the
# provider (206) and USER,TEST (2). Reads only. rpms-rpc#957.
CAPTURE = {
  rpc: "ORWDPS32 VALSCH", entry_point: "VALSCH^ORWDPS33",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  note: "Synthetic demo data; every flow is a read.",
  flows: {
    "schedule_inpatient" => { about: "Medication.valid_schedule?(\"Q2H\")", run: -> { RpmsRpc::Medication.valid_schedule?("Q2H") } },
    "schedule_not_on_file" => {
      about: "Medication.valid_schedule?(\"NOT A SCHEDULE\")", run: -> { RpmsRpc::Medication.valid_schedule?("NOT A SCHEDULE") }
    },
    "schedule_outpatient" => {
      about: "Medication.valid_schedule?(\"DAILY\", setting: :outpatient)", run: -> { RpmsRpc::Medication.valid_schedule?("DAILY", setting: :outpatient) }
    },
    "quantity" => { about: "Medication.valid_quantity?(90)", run: -> { RpmsRpc::Medication.valid_quantity?(90) } },
    "quantity_not_a_number" => { about: "Medication.valid_quantity?(\"ABC\")", run: -> { RpmsRpc::Medication.valid_quantity?("ABC") } },
    "authorized" => { about: "Medication.prescriber_authorization(206)", run: -> { RpmsRpc::Medication.prescriber_authorization(206) } },
    "not_authorized" => { about: "Medication.prescriber_authorization(2)", run: -> { RpmsRpc::Medication.prescriber_authorization(2) } },
    "dea_check" => { about: "Medication.dea_check_fails?(1521, 206)", run: -> { RpmsRpc::Medication.dea_check_fails?(1521, 206) } },
    "max_refills_90_days" => {
      about: "Medication.max_refills(99902, drug_ien: 32, days_supply: 90, orderable_ien: 1521)",
      run: -> { RpmsRpc::Medication.max_refills(99_902, drug_ien: 32, days_supply: 90, orderable_ien: 1521) }
    },
    "orderable_active" => { about: "Order.orderable_inactive_message(1521)", run: -> { RpmsRpc::Order.orderable_inactive_message(1521) } }
  }
}.freeze
