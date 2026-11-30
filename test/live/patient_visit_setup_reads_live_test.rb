# frozen_string_literal: true

require_relative "live_helper"
require_relative "wire_reads"
require "rpms_rpc/api/dg_patient_select"
require "rpms_rpc/api/encounter"
require "rpms_rpc/api/location"
require "rpms_rpc/api/patient"
require "rpms_rpc/api/progress_note"

# The patient and visit setup reads VueCentric makes as it opens a chart, an
# encounter or a note, as the provider (rpms-rpc#957), each checked against
# the file it reads or the routine's rule:
#
# - Location.imo_authorized? (ORIMO IMOLOC): a CLINIC (#44, 2) whose
#   ADMINISTER INPATIENT MEDS? (2802) is YES, and no other location.
# - DgPatientSelect.means_test_message (DG CHK PAT/DIV MEANS TEST): never required
#   while no MEDICAL CENTER DIVISION (#40.8) displays the message in the GUI
#   (35.03).
# - Encounter.visit_types (ORWPCE VISIT): none for a clinic with no ENCOUNTER
#   FORM SETUP FOR CLINICS (#409.95) entry, where GETLST^IBDF18A looks.
# - Patient.remote_facilities (ORWCIRN FACLIST): the routine's reason when
#   there is no remote data.
# - ProgressNote.one_visit_note_exists? (TIU ONE VISIT NOTE?): false on each
#   of the patient's own note visits for a title that allows more than one
#   note per visit, and for a one-per-visit title the visit has no note of.
# - ProgressNote.saved_state (TIU WAS THIS SAVED?): the patient's notes, and
#   nil for another patient's.
#
# Reads only.
class PatientVisitSetupReadsLiveTest < LiveSpec::Test
  include WireReads

  runs_as :provider

  DFN = 4 # DEMO,PATIENT ONE, whose seeded notes these are
  OTHER_DFN = 99_902 # DEMO,PATIENT TWO
  SEED_CHANGED = "the seed may have changed: is this the demo image?"

  def test_imo_is_a_clinic_that_administers_inpatient_meds
    locations = listed("44", ".01;2;2802")
    assert(locations.any? { |l| l[:pieces][1] != "C" }, "a location that is not a clinic; #{SEED_CHANGED}")
    locations.each do |l|
      expected = l[:pieces][1] == "C" && l[:pieces][2] == "1"
      assert_equal expected, RpmsRpc::Location.imo_authorized?(DFN, l[:ien]), "#{l[:pieces][0]} (#{l[:ien]})"
    end
  end

  def test_no_means_test_is_required_where_no_division_displays_it
    divisions = listed("40.8", ".01;35.03")
    refute_empty divisions, SEED_CHANGED
    skip "a division displays MEANS TEST REQUIRED in the GUI; #{SEED_CHANGED}" if divisions.any? { |d| d[:pieces][1] == "Y" }

    [ DFN, OTHER_DFN ].each do |dfn|
      assert_equal({ required: false, message: nil }, RpmsRpc::DgPatientSelect.means_test_message(dfn), "DFN #{dfn}")
    end
  end

  def test_no_clinic_has_visit_types_without_an_encounter_form
    set_up = listed("409.95", ".01").map { |s| s[:pieces][0] }
    clinics = listed("44", ".01;2").select { |l| l[:pieces][1] == "C" }
    refute_empty clinics, SEED_CHANGED
    clinics.each do |c|
      skip "#{c[:pieces][0]} has an ENCOUNTER FORM SETUP FOR CLINICS (#409.95) entry; #{SEED_CHANGED}" if set_up.include?(c[:ien])
      assert_empty RpmsRpc::Encounter.visit_types(c[:ien]), "#{c[:pieces][0]} (#{c[:ien]})"
    end
  end

  def test_remote_facilities_say_why_there_is_no_remote_data
    got = RpmsRpc::Patient.remote_facilities(DFN)
    assert_empty got[:facilities]
    assert_includes [ "CIRN MPI not installed.", "Remote data view not installed.", "Remote access not allowed",
                      "Only local data exists for this patient" ], got[:unavailable]
  end

  def test_one_visit_note_follows_the_titles_rule
    notes = patient_notes(DFN)
    refute_empty notes, "DFN #{DFN} has no note; #{SEED_CHANGED}"
    notes.each do |n|
      next unless RpmsRpc::ProgressNote.document_parameters(n[:title])&.dig(:multiple_per_visit)

      refute RpmsRpc::ProgressNote.one_visit_note_exists?(DFN, n[:title], n[:visit]), "title #{n[:title]} allows more than one note per visit"
    end

    single = listed("8925.95", ".01;.1").find { |t| t[:pieces][1] == "0" } || flunk("no one-per-visit title on #8925.95; #{SEED_CHANGED}")
    visit = notes.map { |n| n[:visit] }.find { |v| notes.none? { |n| n[:visit] == v && n[:title] == single[:pieces][0] } }
    refute RpmsRpc::ProgressNote.one_visit_note_exists?(DFN, single[:pieces][0], visit), "visit #{visit} has no note of title #{single[:pieces][0]}"
  end

  def test_saved_state_answers_only_the_patients_notes
    notes = patient_notes(DFN)
    notes.each { |n| assert_equal true, RpmsRpc::ProgressNote.saved_state(DFN, n[:ien])&.dig(:saved), "note #{n[:ien]}" }
    assert_nil RpmsRpc::ProgressNote.saved_state(OTHER_DFN, notes.first[:ien]), "note #{notes.first[:ien]} is DFN #{DFN}'s"
    assert_nil RpmsRpc::ProgressNote.saved_state(DFN, 999_999_999)
  end

  private

  # The patient's notes on TIU DOCUMENT (#8925), each with its title (.01)
  # and its visit as the "APTLD" index keys it: HOSPITAL LOCATION (1205);
  # EPISODE BEGIN DATE/TIME (.07); VISIT TYPE (.13).
  def patient_notes(dfn)
    listed("8925", ".01;.02;.07;.13;1205").select { |n| n[:pieces][1] == dfn.to_s && !n[:pieces][4].to_s.empty? }.map do |n|
      title, _patient, began, type, location = n[:pieces]
      { ien: n[:ien], title: title, visit: "#{location};#{began};#{type}" }
    end
  end
end
