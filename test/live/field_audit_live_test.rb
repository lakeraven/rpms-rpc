# frozen_string_literal: true

require_relative "live_helper"
require "rpms_rpc/api/audit"
require "rpms_rpc/api/ddr_fileman"
require "rpms_rpc/api/emergency_room"
require "rpms_rpc/server_clock"

# Audit.field_audit reads FileMan's audit trail of one entry through LKR FIELD
# AUDIT (RPC^LKRFAUD), in its own context, which the build gives the provider
# role alone (openrpms#1264; rpms-rpc#754). Stock RPMS audits ER VISIT
# (#9009080) PRESENTING COMPLAINT (field 1) and not INITIAL TRIAGE TIME
# (17.11), so the spec files an ER visit through DDR FILER, as er_visit_live_test.rb
# does, edits its presenting complaint, and reads the edit back: who made it,
# when, and the old and new value. That other roles are refused the read is
# role_refusal_live_test.rb.
#
# WRITES against a disposable local container only.
class FieldAuditLiveTest < LiveSpec::Test
  runs_as :provider
  writes!

  ER_VISIT = 9_009_080
  DFN = 990_014       # NOVEMBER,ROWAN, a synthetic seed patient; unused by other live specs
  VISIT_TYPE = 3      # ER OPTIONS (#9009083) UNSCHEDULED
  COMPLAINT = "1"     # PRESENTING COMPLAINT, audited in the stock DD
  TRIAGE_TIME = "17.11" # INITIAL TRIAGE TIME, not audited

  def fm(time) = RpmsRpc::FilemanDateParser.format_datetime(time)

  def test_an_edit_of_an_audited_field_reads_back_with_its_user_time_and_values
    before = RpmsRpc::ServerClock.now - 60
    ien = file_visit(".01" => fm(before), ".02" => DFN, ".05" => VISIT_TYPE, COMPLAINT => "CHEST PAIN")
    edit(ien, COMPLAINT => "ABDOMINAL PAIN")

    audit = RpmsRpc::Audit.field_audit(file: ER_VISIT, ien: ien)

    assert_equal({ name: "PRESENTING COMPLAINT", audit: "YES, ALWAYS" }, audit[:fields][COMPLAINT])
    assert_equal({ name: "INITIAL TRIAGE TIME", audit: :audit_off }, audit[:fields][TRIAGE_TIME])
    edits = audit[:entries].select { |e| e[:field] == COMPLAINT && e[:old_value] == "CHEST PAIN" }
    assert_equal 1, edits.size, "one edit of field 1 from CHEST PAIN: #{audit[:entries].inspect}"
    entry = edits.first
    assert_equal "ABDOMINAL PAIN", entry[:new_value]
    assert_equal client.duz.to_i, entry[:user_duz], "the provider made the edit"
    assert_operator entry[:at], :>=, before, "recorded at the edit, not before it"
    assert_equal audit[:entries].sort_by { |e| e[:at] }, audit[:entries], "entries come oldest first"
    puts "\n#{role}: ER VISIT #{ien} field 1 #{entry[:old_value]} -> #{entry[:new_value]} by DUZ #{entry[:user_duz]} at #{entry[:at]}"
  end

  def test_an_unknown_file_is_refused_by_the_routine
    error = assert_raises(RpmsRpc::Client::RpcError) { RpmsRpc::Audit.field_audit(file: 99_999_999, ien: 1) }
    assert_match(/no top-level file 99999999/, error.message)
  end

  private

  def file_visit(values)
    rows = values.map { |field, value| { file: ER_VISIT.to_s, field: field, iens: "+1,", value: value.to_s } }
    filed = ddr { RpmsRpc::DdrFileman.filer(mode: "ADD", rows: rows) }
    flunk "setup: DDR FILER did not file the ER visit: #{filed.inspect}" unless filed&.dig(:success)
    Integer(filed[:iens].fetch(1))
  end

  def edit(ien, values)
    rows = values.map { |field, value| { file: ER_VISIT.to_s, field: field, iens: "#{ien},", value: value } }
    filed = ddr { RpmsRpc::DdrFileman.filer(mode: "EDIT", rows: rows) }
    flunk "setup: DDR FILER did not edit ER VISIT #{ien}: #{filed.inspect}" unless filed&.dig(:success)
  end

  def ddr(&) = RpmsRpc::ContextScope.scoped(client, RpmsRpc::EmergencyRoom::CONTEXT, &)
end
