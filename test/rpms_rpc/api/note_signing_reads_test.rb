# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/progress_note"
require_relative "../captured_replies"

# The note editor's signing checks and title list on the replies the demo image
# sent as the provider (test/fixtures/captured_replies/note-signing-reads.yml,
# recorded as flows), replayed through CiaClient's own reads. The round trip
# is test/live/note_signing_reads_live_test.rb. Each note read takes the
# patient and asks whose note it is first (TIU GET ALERT INFO, PatientNote),
# so it answers only the requested patient's note (rpms-rpc#919): notes 1 and
# 5 are DFN 4's.
class NoteSigningReadsTest < Minitest::Test
  SLUG = "note-signing-reads"
  ALERT_INFO = "TIU GET ALERT INFO"

  def teardown
    RpmsRpc.reset!
  end

  def replay(flow)
    @client = CapturedReplies::ReplayCiaClient.new(CapturedReplies.flow_script(SLUG, flow))
    RpmsRpc.configure { |cfg| cfg.client = @client }
    result = yield
    @sent = @client.calls.reject { |c| c[:rpc] == :create_context }.map { |c| [ c[:rpc], c[:params] ] }
    assert_equal CapturedReplies.flow_calls(SLUG, flow), @sent, "#{flow}: what the gem sent"
    result
  end

  def test_a_note_with_text
    assert replay("has_text") { RpmsRpc::ProgressNote.has_text?(4, 1) }
    assert_equal [ ALERT_INFO, "ORWTIU CHKTXT" ], @sent.map(&:first)
  end

  def test_no_request_for_a_telephone_note
    assert_nil replay("request_none") { RpmsRpc::ProgressNote.request_reference(4, 5) }
    assert_equal [ ALERT_INFO, "TIU GET REQUEST" ], @sent.map(&:first)
  end

  def test_why_a_note_may_not_be_attached
    assert_equal({ attachable: false, reason: "CWAD Documents may not be Attached as Interdisciplinary Entries." },
                 replay("attach_cwad") { RpmsRpc::ProgressNote.interdisciplinary_attachable(4, 1) })
    assert_equal({ attachable: false, reason: "You may not ATTACH this COMPLETED TELEPHONE NOTE to an interdisciplinary note." },
                 replay("attach_completed") { RpmsRpc::ProgressNote.interdisciplinary_attachable(4, 5) })
  end

  def test_why_a_note_may_not_receive_an_entry
    assert_equal({ receivable: false, reason: "You may not ATTACH AN INTERDISCIPLINARY ENTRY TO this COMPLETED TELEPHONE NOTE." },
                 replay("receive_completed") { RpmsRpc::ProgressNote.interdisciplinary_receivable(4, 5) })
  end

  # CANDO^TIUSRVA: the provider may not EDIT RECORD a completed note.
  def test_the_provider_may_not_edit_a_completed_note
    assert_equal false, replay("authorize_completed") { RpmsRpc::ProgressNote.authorize(4, 5) }
    assert_equal [ ALERT_INFO, "TIU AUTHORIZATION" ], @sent.map(&:first)
  end

  # DFN 4's notes asked for DFN 99902, and a note not on file: each read
  # answers nil, and the only call sent is the note's patient.
  def test_each_note_read_answers_only_the_requested_patients_note
    {
      "has_text_another_patients" => -> { RpmsRpc::ProgressNote.has_text?(99_902, 1) },
      "has_text_missing" => -> { RpmsRpc::ProgressNote.has_text?(4, 999_999) },
      "request_another_patients" => -> { RpmsRpc::ProgressNote.request_reference(99_902, 5) },
      "request_missing" => -> { RpmsRpc::ProgressNote.request_reference(4, 999_999) },
      "attach_another_patients" => -> { RpmsRpc::ProgressNote.interdisciplinary_attachable(99_902, 1) },
      "attach_missing" => -> { RpmsRpc::ProgressNote.interdisciplinary_attachable(4, 999_999) },
      "receive_another_patients" => -> { RpmsRpc::ProgressNote.interdisciplinary_receivable(99_902, 5) },
      "receive_missing" => -> { RpmsRpc::ProgressNote.interdisciplinary_receivable(4, 999_999) },
      "authorize_another_patients" => -> { RpmsRpc::ProgressNote.authorize(99_902, 5) }
    }.each do |flow, read|
      assert_nil replay(flow, &read), flow
      assert_equal [ ALERT_INFO ], @sent.map(&:first), flow
    end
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

    refute RpmsRpc::ProgressNote.has_text?(4, "abc")
    refute RpmsRpc::ProgressNote.has_text?(nil, 1)
    assert_nil RpmsRpc::ProgressNote.request_reference(4, 0)
    assert_nil RpmsRpc::ProgressNote.interdisciplinary_attachable(4, nil)
    assert_nil RpmsRpc::ProgressNote.interdisciplinary_receivable("4x", 5)
    refute RpmsRpc::ProgressNote.authorize(0, 5)
    refute RpmsRpc::ProgressNote.authorize(4, "05")
    assert_empty RpmsRpc::ProgressNote.titles(class_ien: "x")
    assert_raises(ArgumentError) { RpmsRpc::ProgressNote.titles(direction: 0) }
    assert_empty @client.calls
  end
end
