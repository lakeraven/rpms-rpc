# frozen_string_literal: true

require "rpms_rpc/api/patient_selection"

# VueCentric's patient selection by name (BEHOPTPL LISTALL, then BEHOPTCX
# PTINFO for each patient it keeps), recorded as a flow as the provider test
# role on the demo image. "X" is a name only one synthetic demo patient begins
# with, so the flow stays one page and one identifier read. Reads only.
# rpms-rpc#957.
CAPTURE = {
  rpc: "BEHOPTPL LISTALL", entry_point: "LISTALL^BEHOPTPL",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  note: "Synthetic demo data; every flow is a read.",
  flows: {
    "find_by_name" => { about: "PatientSelection.find(\"X\")", run: -> { RpmsRpc::PatientSelection.find("X") } }
  }
}.freeze
