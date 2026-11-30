# frozen_string_literal: true

require "minitest/autorun"
require "set"
require "rpms_rpc"
require "rpms_rpc/api/clinical_event"
require "rpms_rpc/api/e_signature"
require "rpms_rpc/api/progress_note"
require_relative "../captured_replies"

# ProgressNote.fetch_text and authorize, ESignature.which_action and
# ClinicalEvent.note_visit_string each take the patient and answer only a note of that
# patient (rpms-rpc#919): they ask whose note it is first (TIU GET ALERT INFO,
# PatientNote) and send their own RPC only for the patient's note. Replayed
# from the replies the demo image sent as the provider
# (test/fixtures/captured_replies/note-reads-patient.yml, recorded as flows):
# the note setup filed on DFN 4, and the seed's telephone note 5 on DFN 4.
# Proven live in test/live/note_and_vitals_reads_live_test.rb and
# test/live/progress_note_sign_live_test.rb.
class NoteReadsPatientTest < Minitest::Test
  SLUG = "note-reads-patient"
  ALERT_INFO = "TIU GET ALERT INFO"

  # The capture asked the build which of these it serves, and it served both
  # (tools/captured_replies/note-reads-patient.rb refuses to record otherwise).
  class BuildReplay < CapturedReplies::ReplayCiaClient
    SERVED = Set["ORWPCE NOTEVSTR", "TIU GET ALERT INFO"].freeze

    def served_rpcs(names) = names.to_set & SERVED
  end

  def teardown
    RpmsRpc.reset!
  end

  def note = CapturedReplies.flow_calls(SLUG, "fetch_text").first.last.first

  def replay(flow)
    @flow = flow
    @client = BuildReplay.new(CapturedReplies.flow_script(SLUG, flow))
    RpmsRpc.configure { |cfg| cfg.client = @client }
    yield
  end

  def sent = @client.calls.reject { |c| c[:rpc] == :create_context }.map { |c| [ c[:rpc], c[:params] ] }

  def assert_sent_as_recorded = assert_equal(CapturedReplies.flow_calls(SLUG, @flow), sent, @flow)

  def test_fetch_text_reads_the_patients_own_note
    text = replay("fetch_text") { RpmsRpc::ProgressNote.fetch_text(4, note) }

    assert_match(/STATUS: UNSIGNED/, text)
    assert_match(/^S: cough\nO: afebrile$/, text, "the body setup filed")
    assert_equal [ ALERT_INFO, "TIU GET RECORD TEXT" ], sent.map(&:first)
    assert_sent_as_recorded
  end

  # Its author may edit the unsigned note (CANDO^TIUSRVA answers 1).
  def test_authorize_asks_about_the_patients_own_note
    assert_equal true, replay("authorize_unsigned") { RpmsRpc::ProgressNote.authorize(4, note) }
    assert_equal [ ALERT_INFO, "TIU AUTHORIZATION" ], sent.map(&:first)
    assert_sent_as_recorded
  end

  def test_which_action_answers_for_the_patients_own_notes
    assert_equal :sign, replay("which_action_unsigned") { RpmsRpc::ESignature.which_action(4, note, 206) }
    assert_sent_as_recorded
    assert_equal :cosign, replay("which_action_cosign") { RpmsRpc::ESignature.which_action(4, 5, 206) }
    assert_sent_as_recorded
  end

  def test_note_visit_string_reads_the_patients_own_note
    row = replay("note_visit_string") { RpmsRpc::ClinicalEvent.note_visit_string(5, 4) }

    assert_equal({ location_ien: 11, datetime_raw: "3260904.2344", service_category: "T" }, row)
    assert_equal [ ALERT_INFO, "ORWPCE NOTEVSTR" ], sent.map(&:first)
    assert_sent_as_recorded
  end

  # DFN 4's note asked for DFN 99902: each read answers nil, and the only call
  # sent is the note's patient.
  def test_each_note_read_answers_only_the_requested_patients_note
    {
      "fetch_text_another_patients" => -> { RpmsRpc::ProgressNote.fetch_text(99_902, note) },
      "which_action_another_patients" => -> { RpmsRpc::ESignature.which_action(99_902, note, 206) },
      "note_visit_string_another_patients" => -> { RpmsRpc::ClinicalEvent.note_visit_string(5, 99_902) }
    }.each do |flow, read|
      assert_nil replay(flow, &read), flow
      assert_equal [ ALERT_INFO ], sent.map(&:first), flow
      assert_sent_as_recorded
    end
  end

  def test_invalid_ids_send_nothing
    replay("fetch_text") do
      assert_nil RpmsRpc::ProgressNote.fetch_text(nil, note)
      assert_nil RpmsRpc::ProgressNote.fetch_text(4, "0")
      assert_nil RpmsRpc::ESignature.which_action("4x", note, 206)
      assert_nil RpmsRpc::ClinicalEvent.note_visit_string(note, 0)
    end
    assert_empty sent
  end
end
