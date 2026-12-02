# frozen_string_literal: true

require "rpms_rpc/api/bcma"
require_relative "../../test/live/bcma_give"

# Bcma.med_administrations's read, recorded as flows as the nurse test role,
# the one role the build gives PSB GUI CONTEXT - USER: the BCMA cover sheet of
# a patient after setup gives her due unit-dose dose through the stock PSB
# RPCs, and of a patient with no BCMA orders. rpms-rpc#753.
BCMA_PATIENT = "990016" # PAPA,BLAIR, the synthetic panel patient openrpms#1230 gives the dose to
BCMA_NO_ORDERS = "99902" # DEMO,PATIENT TWO, a demo patient with no inpatient medication orders

CAPTURE = {
  rpc: "PSB COVERSHEET1", entry_point: "RPC^PSBCSUTL",
  signed_on_as: "PROFILE,RN (PRN123, the nurse test role's published demo pair)",
  access: "PRN123", verify: "PRN123!!", context: LiveSpec::BcmaGive::CONTEXT,
  setup: lambda { |client|
    given = LiveSpec::BcmaGive.give_due_dose(client, dfn: BCMA_PATIENT)
    abort "setup: PAPA,BLAIR's due list holds no unit-dose dose to give; nothing written" unless given
    given
  },
  note: "Run on a throwaway container of the release below. The release seeds no unit-dose order, so before the run " \
        "the container was given one through the stock paths openrpms test/bcma_unit_dose_build_level.sh uses " \
        "(ADMIT, ORDER and RPH in its ZTBCMA: $$ADD^BDGAPI, SAVE^ORWDX and SEND^ORWDX as PROFILE,MD, and PSJU VBW " \
        "as PROFILE,RPH): ASPIRIN 325MG PO QD for PAPA,BLAIR, order 1U. Setup then gives the order's due dose " \
        "as the nurse through PSB SCANPT, PSB GETORDERTAB, PSB SCANMED, PSB VALIDATE ORDER and PSB TRANSACTION " \
        "(test/live/bcma_give.rb), as test/live/med_administration_live_test.rb does.",
  flows: {
    "given" => { about: "Bcma.med_administrations(dfn: 990016) after setup gave PAPA,BLAIR's due dose of order 1U",
                 run: -> { RpmsRpc::Bcma.med_administrations(dfn: BCMA_PATIENT) } },
    "no_orders" => { about: "Bcma.med_administrations(dfn: 99902): a patient with no BCMA orders",
                     run: -> { RpmsRpc::Bcma.med_administrations(dfn: BCMA_NO_ORDERS) } }
  }
}.freeze
