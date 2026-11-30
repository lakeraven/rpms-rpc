# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/audit"
require_relative "../captured_replies"

# Audit.field_audit on the replies the demo image sent as the provider
# (test/fixtures/captured_replies/lkr-field-audit.yml, recorded as flows),
# replayed through CiaClient's own reads. The round trip is
# test/live/field_audit_live_test.rb; the refusal of other roles is
# test/live/role_refusal_live_test.rb.
class AuditTest < Minitest::Test
  SLUG = "lkr-field-audit"

  def teardown
    RpmsRpc.reset!
  end

  def replay(flow)
    @client = CapturedReplies::ReplayCiaClient.new(flow ? CapturedReplies.flow_script(SLUG, flow) : {})
    RpmsRpc.configure { |cfg| cfg.client = @client }
  end

  def sent = @client.calls.reject { |c| c[:rpc] == :create_context }.map { |c| [ c[:rpc], c[:params] ] }

  def test_the_audit_trail_of_an_er_visit_names_every_field_and_each_edit
    replay("er_visit")
    ien = CapturedReplies.flow_calls(SLUG, "er_visit").first.last.last

    audit = RpmsRpc::Audit.field_audit(file: 9_009_080, ien: ien)

    assert_equal CapturedReplies.flow_calls(SLUG, "er_visit"), sent
    assert_includes @client.calls, { rpc: :create_context, params: [ "LKR FIELD AUDIT" ] }, "bound its own context"
    assert_equal 99, audit[:fields].size, "the header counts 99 fields"
    assert_equal({ name: "PRESENTING COMPLAINT", audit: "YES, ALWAYS" }, audit[:fields]["1"])
    assert_equal({ name: "ALCOHOL OR DRUGS", audit: :audit_off }, audit[:fields]["2"], "an empty attribute is not audited")
    assert_equal({ name: "INITIAL TRIAGE TIME", audit: :audit_off }, audit[:fields]["17.11"])
    assert_equal 6, audit[:entries].size, "the add's five audited fields and the edit"
    assert_equal({ at: Time.new(2026, 11, 29, 21, 52, 8), field: "1", user_duz: 206,
                   old_value: "CHEST PAIN", new_value: "ABDOMINAL PAIN" }, audit[:entries].last)
    assert_equal [ "" ], audit[:entries].first(5).map { |e| e[:old_value] }.uniq, "the add had no old values"
  end

  def test_the_routines_refusal_raises_with_its_reason
    replay("unknown_file")

    error = assert_raises(RpmsRpc::Client::RpcError) { RpmsRpc::Audit.field_audit(file: "99999999", ien: "1") }

    assert_equal "LKR FIELD AUDIT refused: no top-level file 99999999", error.message
    assert_equal CapturedReplies.flow_calls(SLUG, "unknown_file"), sent
  end

  # The replay client has no reply for any RPC, so a call would fail the test.
  def test_numbers_that_are_not_a_file_and_an_entry_send_nothing
    replay(nil)
    [ [ nil, 1 ], [ "9009080;1", 1 ], [ 9_009_080, 0 ], [ 9_009_080, "1,2" ], [ "", "" ] ].each do |file, ien|
      assert_nil RpmsRpc::Audit.field_audit(file: file, ien: ien), "field_audit(file: #{file.inspect}, ien: #{ien.inspect})"
    end
    assert_empty @client.calls
  end
end
