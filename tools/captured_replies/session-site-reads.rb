# frozen_string_literal: true

require "rpms_rpc/api/orwu"
require "rpms_rpc/api/encounter"
require "rpms_rpc/api/e_signature"
require "rpms_rpc/api/order"

# The date, name and site reads VueCentric makes around a chart and an order
# (ORWD DT, ORWU VALDT, ORWU EXTNAME, ORWPCE ANYTIME, ORWOR PKIUSE, ORWOR
# PKISITE, ORWPFSS IS PFSS ACTIVE?, each in OR CPRS GUI CHART), recorded as
# flows as the provider test role on the demo image. Reads only. rpms-rpc#957.
CAPTURE = {
  rpc: "ORWD DT", entry_point: "DT^ORWD",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  note: "Synthetic demo data; every flow is a read.",
  flows: {
    "dialog_today" => { about: "Orwu.dialog_datetime(\"T\")", run: -> { RpmsRpc::Orwu.dialog_datetime("T") } },
    "dialog_tomorrow_at_eight" => { about: "Orwu.dialog_datetime(\"T+1@08:00\")", run: -> { RpmsRpc::Orwu.dialog_datetime("T+1@08:00") } },
    "dialog_rejected" => { about: "Orwu.dialog_datetime(\"FOO\")", run: -> { RpmsRpc::Orwu.dialog_datetime("FOO") } },
    "valid_week_ago" => { about: "Orwu.valid_datetime(\"T-7\")", run: -> { RpmsRpc::Orwu.valid_datetime("T-7") } },
    "valid_rejected" => { about: "Orwu.valid_datetime(\"FOO\")", run: -> { RpmsRpc::Orwu.valid_datetime("FOO") } },
    "external_name" => { about: "Orwu.external_name(206, 200)", run: -> { RpmsRpc::Orwu.external_name(206, 200) } },
    "external_name_missing" => { about: "Orwu.external_name(999999, 200)", run: -> { RpmsRpc::Orwu.external_name(999_999, 200) } },
    "anytime_encounters" => { about: "Encounter.anytime_encounters?", run: -> { RpmsRpc::Encounter.anytime_encounters? } },
    "pki_user" => { about: "ESignature.pki_user?", run: -> { RpmsRpc::ESignature.pki_user? } },
    "pki_site" => { about: "ESignature.pki_site?", run: -> { RpmsRpc::ESignature.pki_site? } },
    "pfss_active" => { about: "Order.pfss_active?", run: -> { RpmsRpc::Order.pfss_active? } }
  }
}.freeze
