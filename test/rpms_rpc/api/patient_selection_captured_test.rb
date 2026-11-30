# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/patient_selection"
require_relative "../captured_replies"

# Patient selection by name on the replies the demo image sent as the provider
# (test/fixtures/captured_replies/patient-selection-find.yml, recorded as a
# flow), replayed through CiaClient's own reads. LISTALL pages the name index
# from just before "X" and answers every name after it; the search keeps the
# one that begins with "X" and reads its identifiers with PTINFO. The round
# trip is test/live/patient_selection_live_test.rb.
class PatientSelectionCapturedTest < Minitest::Test
  SLUG = "patient-selection-find"

  def teardown
    RpmsRpc.reset!
  end

  def test_a_name_keeps_the_patients_it_begins_and_reads_their_identifiers
    client = CapturedReplies::ReplayCiaClient.new(CapturedReplies.flow_script(SLUG, "find_by_name"))
    RpmsRpc.configure { |cfg| cfg.client = client }

    found = RpmsRpc::PatientSelection.find("X")

    assert_equal [ { dfn: 990_024, name: "XRAY,RILEY", dob: Date.new(2001, 12, 14), sex: "M", hrn: "990024", sensitive: false } ], found
    sent = client.calls.reject { |c| c[:rpc] == :create_context }.map { |c| [ c[:rpc], c[:params] ] }
    assert_equal CapturedReplies.flow_calls(SLUG, "find_by_name"), sent
  end
end
