# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/progress_note"
require_relative "../captured_replies"

# The note editor's title reads on the replies the demo image sent as the
# provider (test/fixtures/captured_replies/note-title-reads.yml, recorded as
# flows), replayed through CiaClient's own reads. The round trip is
# test/live/note_title_reads_live_test.rb.
class NoteTitleReadsTest < Minitest::Test
  SLUG = "note-title-reads"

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

  # title_ien takes the patient and asks whose note it is first (TIU GET
  # ALERT INFO, PatientNote; rpms-rpc#919). Note 1 is DFN 4's: asked for DFN
  # 99902, or for a note not on file, it answers nil with only that read sent.
  def test_a_notes_title_and_none_for_another_patients_note_or_one_not_on_file
    assert_equal 15, replay("title_of_note") { RpmsRpc::ProgressNote.title_ien(4, 1) }
    assert_nil replay("title_of_missing_note") { RpmsRpc::ProgressNote.title_ien(4, 999_999) }
    assert_nil replay("title_of_another_patients_note") { RpmsRpc::ProgressNote.title_ien(99_902, 1) }
    assert_equal [ "TIU GET ALERT INFO" ], CapturedReplies.flow_calls(SLUG, "title_of_another_patients_note").map(&:first)
  end

  def test_a_titles_print_name_and_none_for_a_title_not_on_file
    assert_equal "Cardiology Consult", replay("print_name") { RpmsRpc::ProgressNote.title_print_name(251) }
    assert_nil replay("print_name_missing") { RpmsRpc::ProgressNote.title_print_name(999_999) }
  end

  def test_which_titles_are_consult_and_record_flag_titles
    assert replay("consult_title") { RpmsRpc::ProgressNote.consult_title?(251) }
    refute replay("not_consult_title") { RpmsRpc::ProgressNote.consult_title?(15) }
    refute replay("record_flag_title") { RpmsRpc::ProgressNote.record_flag_title?(15) }
  end

  def test_the_provider_needs_no_cosigner_for_a_consult_note
    refute replay("requires_cosignature") { RpmsRpc::ProgressNote.requires_cosignature?(251, user_duz: 206) }
  end

  # Nothing is sent for an IEN that is not a positive integer.
  def test_an_id_that_is_not_one_sends_nothing
    @client = CapturedReplies::ReplayCiaClient.new({})
    RpmsRpc.configure { |cfg| cfg.client = @client }

    assert_nil RpmsRpc::ProgressNote.title_ien(4, "abc")
    assert_nil RpmsRpc::ProgressNote.title_ien(nil, 1)
    assert_nil RpmsRpc::ProgressNote.title_print_name(0)
    refute RpmsRpc::ProgressNote.consult_title?(nil)
    refute RpmsRpc::ProgressNote.requires_cosignature?(251, user_duz: "x")
    assert_empty @client.calls
  end
end
