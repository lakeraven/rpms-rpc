# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/progress_note"
require_relative "../captured_replies"

# The note editor's signing checks and title list on the replies the demo image
# sent as the provider (test/fixtures/captured_replies/note-signing-reads.yml,
# recorded as flows), replayed through CiaClient's own reads. The round trip
# is test/live/note_signing_reads_live_test.rb.
class NoteSigningReadsTest < Minitest::Test
  SLUG = "note-signing-reads"

  def teardown
    RpmsRpc.reset!
  end

  def replay(flow)
    @client = CapturedReplies::ReplayCiaClient.new(CapturedReplies.flow_script(SLUG, flow))
    RpmsRpc.configure { |cfg| cfg.client = @client }
    result = yield
    sent = @client.calls.reject { |c| c[:rpc] == :create_context }.map { |c| [ c[:rpc], c[:params] ] }
    assert_equal CapturedReplies.flow_calls(SLUG, flow), sent, "#{flow}: what the gem sent"
    result
  end

  def test_a_note_with_text_and_one_not_on_file
    assert replay("has_text") { RpmsRpc::ProgressNote.has_text?(1) }
    refute replay("has_text_missing") { RpmsRpc::ProgressNote.has_text?(999_999) }
  end

  def test_no_request_for_a_telephone_note_or_a_note_not_on_file
    assert_nil replay("request_none") { RpmsRpc::ProgressNote.request_reference(5) }
    assert_nil replay("request_missing") { RpmsRpc::ProgressNote.request_reference(999_999) }
  end

  def test_why_a_note_may_not_be_attached
    assert_equal({ attachable: false, reason: "CWAD Documents may not be Attached as Interdisciplinary Entries." },
                 replay("attach_cwad") { RpmsRpc::ProgressNote.interdisciplinary_attachable(1) })
    assert_equal({ attachable: false, reason: "You may not ATTACH this COMPLETED TELEPHONE NOTE to an interdisciplinary note." },
                 replay("attach_completed") { RpmsRpc::ProgressNote.interdisciplinary_attachable(5) })
    assert_equal({ attachable: false, reason: "Document #999999 does not exist." },
                 replay("attach_missing") { RpmsRpc::ProgressNote.interdisciplinary_attachable(999_999) })
  end

  def test_why_a_note_may_not_receive_an_entry
    assert_equal({ receivable: false, reason: "You may not ATTACH AN INTERDISCIPLINARY ENTRY TO this COMPLETED TELEPHONE NOTE." },
                 replay("receive_completed") { RpmsRpc::ProgressNote.interdisciplinary_receivable(5) })
    assert_equal({ receivable: false, reason: nil }, replay("receive_missing") { RpmsRpc::ProgressNote.interdisciplinary_receivable(999_999) })
  end

  def test_a_page_of_titles_either_way
    titles = replay("titles") { RpmsRpc::ProgressNote.titles }
    assert_equal 44, titles.size, "LONGLIST pages 44 at a time"
    assert_equal({ ien: 17, name: "ADVERSE REACTION/ALLERGY" }, titles[2])
    assert_equal({ ien: 17, name: "ADVERSE  <ADVERSE REACTION/ALLERGY>" }, titles[0], "a synonym names its title")
    backwards = replay("titles_backwards") { RpmsRpc::ProgressNote.titles(from: "ZZZ", direction: -1) }
    assert_equal({ ien: 15, name: "WARNING  <CLINICAL WARNING>" }, backwards[2])
  end

  # Nothing is sent for an IEN that is not a positive integer.
  def test_an_id_that_is_not_one_sends_nothing
    @client = CapturedReplies::ReplayCiaClient.new({})
    RpmsRpc.configure { |cfg| cfg.client = @client }

    refute RpmsRpc::ProgressNote.has_text?("abc")
    assert_nil RpmsRpc::ProgressNote.request_reference(0)
    assert_nil RpmsRpc::ProgressNote.interdisciplinary_attachable(nil)
    assert_nil RpmsRpc::ProgressNote.interdisciplinary_receivable(-1)
    assert_empty RpmsRpc::ProgressNote.titles(class_ien: "x")
    assert_raises(ArgumentError) { RpmsRpc::ProgressNote.titles(direction: 0) }
    assert_empty @client.calls
  end
end
