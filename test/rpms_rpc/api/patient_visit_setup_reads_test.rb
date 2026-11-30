# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/dg_patient_select"
require "rpms_rpc/api/encounter"
require "rpms_rpc/api/location"
require "rpms_rpc/api/patient"
require "rpms_rpc/api/progress_note"
require_relative "../captured_replies"

# The patient and visit setup reads VueCentric makes, on the replies the demo
# image sent as the provider
# (test/fixtures/captured_replies/patient-visit-setup-reads.yml, recorded as
# flows), replayed through CiaClient's own reads. The round trip is
# test/live/patient_visit_setup_reads_live_test.rb.
class PatientVisitSetupReadsTest < Minitest::Test
  SLUG = "patient-visit-setup-reads"
  VISIT = "3;3261130.08;A"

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

  def test_no_demo_location_takes_inpatient_medications_in_a_clinic
    refute replay("imo_clinic") { RpmsRpc::Location.imo_authorized?(4, 3) }
    refute replay("imo_ward") { RpmsRpc::Location.imo_authorized?(4, 16) }
    assert_equal [ [ "ORIMO IMOLOC", [ "3", "4" ] ] ], CapturedReplies.flow_calls(SLUG, "imo_clinic"), "the location, then the patient"
  end

  def test_means_test_visit_types_and_remote_facilities
    assert_equal({ required: false, message: nil }, replay("means_test") { RpmsRpc::DgPatientSelect.means_test_message(4) })
    assert_empty replay("visit_types") { RpmsRpc::Encounter.visit_types(3) }
    assert_equal({ facilities: [], unavailable: "CIRN MPI not installed." }, replay("remote_facilities") { RpmsRpc::Patient.remote_facilities(4) })
  end

  def test_one_visit_note
    refute replay("one_visit_note") { RpmsRpc::ProgressNote.one_visit_note_exists?(4, 3, VISIT) }
  end

  # The patient's own note is asked about; another patient's note sends only
  # the read that names the note's patient and answers nil.
  def test_saved_state_asks_only_about_the_patients_note
    assert_equal({ saved: true, reason: nil }, replay("saved_state") { RpmsRpc::ProgressNote.saved_state(4, 1) })
    assert_nil replay("saved_state_other_patient") { RpmsRpc::ProgressNote.saved_state(99_902, 1) }
    assert_equal [ "TIU GET ALERT INFO" ], CapturedReplies.flow_calls(SLUG, "saved_state_other_patient").map(&:first)
  end

  # A reply that is not the routine's raises rather than reading as an
  # answer: each flow's own replies, with the read's reply replaced.
  def test_a_reply_that_is_not_the_routines_raises
    {
      [ "imo_clinic", "ORIMO IMOLOC", "5\x00YES" ] => -> { RpmsRpc::Location.imo_authorized?(4, 3) },
      [ "means_test", "DG CHK PAT/DIV MEANS TEST", "5\x002\r" ] => -> { RpmsRpc::DgPatientSelect.means_test_message(4) },
      [ "visit_types", "ORWPCE VISIT", "5\x00^VISIT TYPES\r" ] => -> { RpmsRpc::Encounter.visit_types(3) },
      [ "remote_facilities", "ORWCIRN FACLIST", "5\x00^\r" ] => -> { RpmsRpc::Patient.remote_facilities(4) },
      [ "one_visit_note", "TIU ONE VISIT NOTE?", "5\x002" ] => -> { RpmsRpc::ProgressNote.one_visit_note_exists?(4, 3, VISIT) },
      [ "saved_state", "TIU WAS THIS SAVED?", "6\x000" ] => -> { RpmsRpc::ProgressNote.saved_state(4, 1) }
    }.each do |(flow, rpc, reply), read|
      script = CapturedReplies.flow_script(SLUG, flow).merge(rpc => [ reply.b ])
      RpmsRpc.configure { |cfg| cfg.client = CapturedReplies::ReplayCiaClient.new(script) }
      assert_raises(RpmsRpc::Client::RpcError, "#{rpc} answered #{reply.inspect}") { read.call }
    end
  end

  # Nothing is sent for an argument that cannot be one.
  def test_an_argument_that_is_not_one_sends_nothing
    @client = CapturedReplies::ReplayCiaClient.new({})
    RpmsRpc.configure { |cfg| cfg.client = @client }

    assert_nil RpmsRpc::Location.imo_authorized?(4, "3x")
    assert_nil RpmsRpc::DgPatientSelect.means_test_message(0)
    assert_empty RpmsRpc::Encounter.visit_types("")
    assert_nil RpmsRpc::Patient.remote_facilities("4;1")
    assert_nil RpmsRpc::ProgressNote.one_visit_note_exists?(4, 3, "3;today;A")
    assert_nil RpmsRpc::ProgressNote.saved_state(4, "1x")
    assert_empty @client.calls
  end
end
