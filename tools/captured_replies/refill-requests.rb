# frozen_string_literal: true

require "date"
require "rpms_rpc/api/refill_request"
require "rpms_rpc/api/ddr_fileman"
require "rpms_rpc/api/orwu"

# The e-prescribing refill queue reads (APSPESG GETLIST, APSPESG GETREC, APSPESG
# QUEVWCNT, APSPESG1 DETAIL, APSPES2 RREQSTAT, each in CIAV VUECENTRIC), as the
# provider test role, on one synthetic renewal request (rpms-rpc#959). The demo
# image has no e-prescribing data and no RPC that receives a pharmacy's
# request, so the setup files one through DDR FILER: a synthetic pharmacy in
# APSP PHARMACY LIST (#9009033.9) and a request in APSP REFILL REQUESTS
# (#9009033.91) for the demo patient DFN 990001 and PROFILE,MD. Its HL7
# MESSAGE (5) is word processing, which DDR FILER cannot file, so what the
# message says reads blank. Run on a throwaway container only.
REFILL = RpmsRpc::RefillRequest
REFILL_DFN = 990_001
$refill_ien = nil # rubocop:disable Style/GlobalVars

def file_refill_request(session)
  RpmsRpc.configure { |cfg| cfg.client = session }
  file = lambda do |rows|
    filed = RpmsRpc::DdrFileman.filer(mode: "ADD", rows: rows)
    raise "DDR FILER refused: #{filed.inspect}" unless filed && filed[:success]

    filed[:iens].fetch(1)
  end
  pharmacy = file.call([
    [ ".01", "DEMO PHARMACY" ], [ ".02", "0000001" ], [ ".1", "DEMO PHARMACY" ], [ "1.1", "1 DEMO WAY" ],
    [ "1.3", "ANYWHERE" ], [ "1.4", "MT" ], [ "1.5", "59000" ], [ "2.1", "4065550100" ], [ "2.2", "4065550101" ],
    [ "6.1", "N" ]
  ].map { |field, value| { file: "9009033.9", field: field, iens: "+1,", value: value } })
  received = RpmsRpc::Orwu.fileman_datetime("NOW")
  request = [
    [ ".01", "DEMO959RR1" ], [ ".03", "5" ], [ ".04", received ], [ ".11", "DMP" ], [ ".12", "R" ],
    [ "1.1", "1521" ], [ "1.12", "0" ], [ "1.2", REFILL_DFN.to_s ], [ "1.3", "206" ], [ "1.4", "30" ],
    [ "1.5", "30" ], [ "1.6", "10" ], [ "1.7", pharmacy ], [ "1.9", "2" ]
  ].map { |field, value| { file: "9009033.91", field: field, iens: "+1,", value: value } }
  request << { file: "9009033.912", field: ".01", iens: "+2,+1,", value: "30 TABLET" }
  request << { file: "9009033.913", field: ".01", iens: "+3,+1,", value: "TAKE ONE TABLET BY MOUTH EVERY DAY" }
  $refill_ien = file.call(request) # rubocop:disable Style/GlobalVars
  {}
ensure
  RpmsRpc.reset!
end

def refill_ien = $refill_ien || raise("the setup filed no request") # rubocop:disable Style/GlobalVars

CAPTURE = {
  rpc: "APSPESG GETLIST", entry_point: "GETLIST^APSPESG",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  note: "Synthetic demo data. The setup files a synthetic pharmacy (#9009033.9) and one synthetic renewal " \
        "request (#9009033.91, status 5, TO BE MAPPED) for DFN 990001 through DDR FILER; every flow is a read.",
  setup: ->(session) { file_refill_request(session) },
  calls: [
    { name: "getlist_without_arguments", rpc: "APSPESG GETLIST", inputs: [], expect_error: true,
      about: "APSPESG GETLIST with no arguments: GETLIST^APSPESG reads TCHK unguarded, and the broker answers the M error" }
  ],
  flows: {
    "queue" => { about: "RefillRequest.queue: the unprocessed renewal requests, by status", run: -> { REFILL.queue } },
    "queue_by_date" => { about: "RefillRequest.queue(types: [:renewal, :change], from: yesterday, to: today)",
                         run: -> { REFILL.queue(types: %i[renewal change], from: Date.today - 1, to: Date.today) } },
    "queue_denied" => { about: "RefillRequest.queue(statuses: [3]): no denied request", run: -> { REFILL.queue(statuses: [ 3 ]) } },
    "status" => { about: "RefillRequest.status of the request", run: -> { REFILL.status(refill_ien) } },
    "status_not_on_file" => { about: "RefillRequest.status(999999)", run: -> { REFILL.status(999_999) } },
    "mapping" => { about: "RefillRequest.mapping of the request", run: -> { REFILL.mapping(refill_ien) } },
    "mapping_not_on_file" => { about: "RefillRequest.mapping(999999)", run: -> { REFILL.mapping(999_999) } },
    "detail" => { about: "RefillRequest.detail of the request", run: -> { REFILL.detail(refill_ien) } },
    "detail_not_on_file" => { about: "RefillRequest.detail(999999)", run: -> { REFILL.detail(999_999) } },
    "queue_count" => { about: "RefillRequest.queue_count(990001), the request's patient", run: -> { REFILL.queue_count(REFILL_DFN) } },
    "queue_count_other_patient" => { about: "RefillRequest.queue_count(990002)", run: -> { REFILL.queue_count(990_002) } }
  }
}.freeze
