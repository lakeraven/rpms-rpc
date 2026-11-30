# frozen_string_literal: true

require "rpms_rpc/api/encounter"
require "rpms_rpc/api/medication"
require "rpms_rpc/api/order"
require "rpms_rpc/api/progress_note"

# The encounter, dosing, order and note-title reads VueCentric makes around a
# visit, a prescription and a note (ORWPCE HASCPT, ORWPCE GET SET OF CODES,
# ORWDPS1 DFLTSPLY, ORWDPS2 DAY2QTY, ORDEA CSVALUE, TIU PERSONAL TITLE LIST,
# TIU GET DOCUMENT PARAMETERS, each in OR CPRS GUI CHART), recorded as flows
# as the provider test role on the demo image: an education topic and a
# health factor, a field's set of codes with and without "(None selected)"
# and a field with none, the days supply and quantity for DFN 99902's
# aspirin, its seeded prescription and another patient's order, the
# provider's personal titles, and a title's document parameters, inherited,
# its own, and for a title not on file. Reads only. rpms-rpc#957.
DOSE = [ { units: "1", schedule: "Q2H" } ].freeze
CAPTURE = {
  rpc: "ORWPCE HASCPT", entry_point: "HASCPT^ORWPCE2",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  note: "Synthetic demo data; every flow is a read.",
  flows: {
    "cpt_mappings" => { about: "Encounter.cpt_mappings([\"5849;AUTTEDT(\", \"188;AUTTHF(\"])",
                        run: -> { RpmsRpc::Encounter.cpt_mappings([ "5849;AUTTEDT(", "188;AUTTHF(" ]) } },
    "field_codes" => { about: "Encounter.field_codes(\"9000010.16\", \".06\")", run: -> { RpmsRpc::Encounter.field_codes("9000010.16", ".06") } },
    "field_codes_with_none" => { about: "Encounter.field_codes(\"9000010.16\", \".06\", with_none: true)",
                                  run: -> { RpmsRpc::Encounter.field_codes("9000010.16", ".06", with_none: true) } },
    "no_field_codes" => { about: "Encounter.field_codes(\"9000010.16\", \".01\")", run: -> { RpmsRpc::Encounter.field_codes("9000010.16", ".01") } },
    "default_days_supply" => { about: "Medication.default_days_supply(99902, drug_ien: 32, orderable_ien: 1521, doses: 1 Q2H)",
                               run: -> { RpmsRpc::Medication.default_days_supply(99_902, drug_ien: 32, orderable_ien: 1521, doses: DOSE) } },
    "quantity_for_days" => { about: "Medication.quantity_for_days(99902, drug_ien: 32, days_supply: 30, doses: 1 Q2H)",
                             run: -> { RpmsRpc::Medication.quantity_for_days(99_902, drug_ien: 32, days_supply: 30, doses: DOSE) } },
    "quantity_no_frequency" => { about: "Medication.quantity_for_days(99902, drug_ien: 32, days_supply: 30, doses: 1 BID)",
                                 run: lambda {
                                   RpmsRpc::Medication.quantity_for_days(99_902, drug_ien: 32, days_supply: 30, doses: [ { units: "1", schedule: "BID" } ])
                                 } },
    "controlled_substance" => { about: "Order.controlled_substance?(99902, 4)", run: -> { RpmsRpc::Order.controlled_substance?(99_902, 4) } },
    "controlled_substance_other_patient" => { about: "Order.controlled_substance?(99902, 1), an order of another patient",
                                              run: -> { RpmsRpc::Order.controlled_substance?(99_902, 1) } },
    "personal_titles" => { about: "ProgressNote.personal_titles(user_duz: 206)", run: -> { RpmsRpc::ProgressNote.personal_titles(user_duz: 206) } },
    "document_parameters_inherited" => { about: "ProgressNote.document_parameters(17)", run: -> { RpmsRpc::ProgressNote.document_parameters(17) } },
    "document_parameters_own" => { about: "ProgressNote.document_parameters(244)", run: -> { RpmsRpc::ProgressNote.document_parameters(244) } },
    "document_parameters_missing" => { about: "ProgressNote.document_parameters(999999)", run: -> { RpmsRpc::ProgressNote.document_parameters(999_999) } }
  }
}.freeze
