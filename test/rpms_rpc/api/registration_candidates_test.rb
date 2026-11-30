# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/agg"
require "rpms_rpc/api/registration"
require_relative "../captured_replies"

# Agg.registration_candidates on the reply the demo image sent as the front
# desk clerk for a patient on file with a synthetic SSN
# (test/fixtures/captured_replies/registration-candidates.yml). A candidate
# row carries the last four digits of an SSN and never the whole number,
# whatever the lookup answers.
class RegistrationCandidatesTest < Minitest::Test
  SLUG = "registration-candidates"
  UNA = { name: "LASTFOURDEMO,UNA", dob: Date.new(1904, 4, 4), sex: "F", ssn: "666-55-4321" }.freeze

  def teardown
    RpmsRpc.reset!
  end

  def candidates
    client = CapturedReplies::ReplayCiaClient.new(CapturedReplies.flow_script(SLUG, "candidates"))
    RpmsRpc.configure { |cfg| cfg.client = client }
    rows = RpmsRpc::Agg.registration_candidates(RpmsRpc::Registration.send(:agg_add_params, UNA))
    sent = client.calls.reject { |c| c[:rpc] == :create_context }.map { |c| [ c[:rpc], c[:params] ] }
    assert_equal CapturedReplies.flow_calls(SLUG, "candidates"), sent, "what the gem sent"
    rows
  end

  def test_a_candidate_carries_the_last_four_digits_of_an_ssn
    reply = CapturedReplies.flow_script(SLUG, "candidates").fetch("AGG LOOKUP PATIENTS").first
    assert_includes reply, "666554321", "the recorded reply holds the whole number"

    row = candidates.find { |r| r[:name] == "LASTFOURDEMO,UNA" }
    refute_nil row
    assert_equal "4321", row[:ssn_last4]
    assert_nil row[:ssn]
    assert_equal true, row[:ssn_masked]
    refute(row.values.any? { |v| v.to_s.include?("666554321") || v.to_s.include?("66655") }, "no other field carries the number")
  end
end
