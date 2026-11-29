# frozen_string_literal: true

require "rpms_rpc/api/audit"
require "rpms_rpc/api/ddr_fileman"
require "rpms_rpc/api/emergency_room"

# Audit.field_audit's reads, recorded as flows as the provider test role, the
# one role the build gives LKR FIELD AUDIT: the audit trail of an ER visit
# setup files and edits, and the routine's refusal of a file that is not one.
# rpms-rpc#754.
AUDIT_STATE = {}
AUDIT_ER_VISIT = "9009080"

def audit_file_er_visit(mode, iens, values)
  rows = values.map { |field, value| { file: AUDIT_ER_VISIT, field: field, iens: iens, value: value } }
  filed = RpmsRpc::DdrFileman.filer(mode: mode, rows: rows)
  raise "DDR FILER #{mode}: #{filed.inspect}" unless filed&.dig(:success)

  filed
end

# The refusal the gem raises on the routine's -1^why; the flow keeps the reply.
def audit_refused
  yield
  raise "expected Client::RpcError"
rescue RpmsRpc::Client::RpcError
  nil
end

CAPTURE = {
  rpc: "LKR FIELD AUDIT", entry_point: "RPC^LKRFAUD",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!", context: RpmsRpc::EmergencyRoom::CONTEXT,
  setup: lambda { |client|
    RpmsRpc.configure { |cfg| cfg.client = client }
    now = Array(client.call_rpc("ORWU DT", "NOW")).first.to_s
    ien = audit_file_er_visit("ADD", "+1,", ".01" => now, ".02" => "990014", ".05" => "3", "1" => "CHEST PAIN")[:iens].fetch(1)
    audit_file_er_visit("EDIT", "#{ien},", "1" => "ABDOMINAL PAIN")
    RpmsRpc.reset!
    AUDIT_STATE[:ien] = ien
    { ien: ien }
  },
  note: "Run on a throwaway container. Setup files one ER VISIT (#9009080) for synthetic patient DFN 990014 " \
        "through DDR FILER with PRESENTING COMPLAINT (field 1, audited in the stock DD) CHEST PAIN, then edits " \
        "it to ABDOMINAL PAIN, as test/live/field_audit_live_test.rb does.",
  flows: {
    "er_visit" => { about: "Audit.field_audit(file: 9009080, ien: <the visit setup filed>)",
                    run: -> { RpmsRpc::Audit.field_audit(file: AUDIT_ER_VISIT, ien: AUDIT_STATE.fetch(:ien)) } },
    "unknown_file" => { about: "Audit.field_audit(file: 99999999, ien: 1): the routine's -1^why, which the gem raises",
                        run: -> { audit_refused { RpmsRpc::Audit.field_audit(file: "99999999", ien: "1") } } }
  }
}.freeze
