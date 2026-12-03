# frozen_string_literal: true

require_relative "live_helper"
require_relative "wire_reads"
require "rpms_rpc/api/allergy"
require "rpms_rpc/api/patient"
require "rpms_rpc/api/encounter"
require "rpms_rpc/api/problem"
require "rpms_rpc/api/reminders"
require "rpms_rpc/api/medication"
require "rpms_rpc/api/authentication"
require "rpms_rpc/api/practitioner"
require "rpms_rpc/api/location"
require "rpms_rpc/api/exam_component"

# The reads VueCentric's Cover Sheet components and chart context objects
# make, through the gem's wrappers, as the provider (rpms-rpc#957), each
# checked against the file it reads or the read that answers the same
# question:
#
# - Allergy.cover_sheet (BEHOARCV LIST): the patient's PATIENT ALLERGIES
#   (#120.8) entries, each REACTANT as filed.
# - Encounter.cover_sheet (BEHOENCV LIST): each row is one of the patient's
#   VISIT (#9000010) entries, with its date and location, newest first.
# - Problem.cover_sheet (BEHOPLCV LIST): every PROBLEM (#9000011) of the
#   patient not inactive, with its status and last modified date.
# - Reminders.cover_sheet (BEHORMCV LIST): each reminder's PRINT NAME (#811.9).
# - Medication.cover_sheet (BEHORXCV LIST): the active prescription's ORDER
#   (#100) is the patient's.
# - Patient.address_and_phones (BEHOPTCX PTINFO1): PATIENT (#2) as filed.
# - Authentication.user_context and keys_held (BEHOUSCX USERINFO, HASKEYS):
#   the signed-on user, and the keys ORWU NPHASKEY says they hold.
# - Practitioner.names_from (BEHOUSCX NEWPERS): NEW PERSON (#200) names
#   after the one asked from, ascending, each its entry's.
# - Location.clinics and stop_code? (BEHOENCX CLINLOC, ISSTOPCD): clinics of
#   HOSPITAL LOCATION (#44), and a clinic's AMIS stop code (#40.7, 1).
# - ExamComponent.result_codes (BEHOENP1 EXAMCODE): the results
#   ExamComponent.results names, each with its code.
# - Encounter.data_entry (BEHOENP1 LOAD): a visit's date, location and V
#   PROVIDER entries as filed; nothing for another patient's visit.
#
# Reads only.
class BehoChartReadsLiveTest < LiveSpec::Test
  include WireReads

  runs_as :provider

  TWO = 99_902 # DEMO,PATIENT TWO: a PENICILLIN allergy, a prescription, vitals on visit 1
  ONE = 4 # DEMO,PATIENT ONE: a BEE POLLEN allergy, a CLINICAL WARNING note, problems, an address
  NOT_ON_FILE = 999_999_999
  SEED_CHANGED = "the seed may have changed: is this the demo image?"

  def test_allergies_on_the_cover_sheet_are_the_patients_entries
    filed = listed("120.8", ".01;.02").select { |e| e[:pieces][0] == TWO.to_s }
    refute_empty filed, SEED_CHANGED
    listed = RpmsRpc::Allergy.cover_sheet(TWO)
    assert_equal filed.map { |e| [ e[:ien].to_i, e[:pieces][1] ] }.sort, listed[:entries].map { |a| [ a[:ien], a[:reactant] ] }.sort
    assert_equal [ "HIVES" ], listed[:entries].find { |a| a[:reactant] == "PENICILLIN" }[:reactions]
    assert_equal "No Allergy Assessment", RpmsRpc::Allergy.cover_sheet(NOT_ON_FILE)[:message]
  end

  def test_visits_on_the_cover_sheet_are_the_patients_visits
    got = RpmsRpc::Encounter.cover_sheet(ONE)
    refute_empty got, SEED_CHANGED
    got.select { |v| v[:visit_ien] }.each do |visit|
      filed = entry("9000010", visit[:visit_ien], ".01;.05;.22")
      assert_equal ONE.to_s, filed.dig(".05", :internal), "visit #{visit[:visit_ien]} is the patient's"
      assert_equal RpmsRpc::FilemanDateParser.parse_datetime_or_date(filed.dig(".01", :internal)), visit[:datetime]
      assert_equal filed.dig(".22", :internal).to_s, visit[:location_ien].to_s, "visit #{visit[:visit_ien]}'s location"
    end
    assert_equal got.map { |v| v[:datetime] }.sort.reverse, got.map { |v| v[:datetime] }, "newest first"
  end

  def test_problems_on_the_cover_sheet_are_the_patients_problems_not_inactive
    filed = listed("9000011", ".02;.12;.03").select { |e| e[:pieces][0] == ONE.to_s && e[:pieces][1] != "I" }
    refute_empty filed, SEED_CHANGED
    got = RpmsRpc::Problem.cover_sheet(ONE)
    assert_equal filed.map { |e| e[:ien].to_i }.sort, got.map { |p| p[:ien] }.sort
    got.each do |problem|
      on_file = filed.find { |e| e[:ien].to_i == problem[:ien] }
      assert_equal on_file[:pieces][1], problem[:status], "problem #{problem[:ien]}'s status"
      assert_equal RpmsRpc::FilemanDateParser.parse_datetime_or_date(on_file[:pieces][2]), problem[:last_modified]
    end
    assert(got.any? { |p| p[:narrative].start_with?("Type 2 diabetes mellitus") && p[:snomed_concept] == "44054006" }, got.inspect)
  end

  def test_cover_sheet_reminders_are_named_as_their_definitions
    got = RpmsRpc::Reminders.cover_sheet(TWO)
    refute_empty got, SEED_CHANGED
    got.each { |r| assert_equal entry("811.9", r[:ien], "1.2").dig("1.2", :external), r[:name], "reminder #{r[:ien]}" }
    assert_equal "DUE NOW", got.find { |r| r[:name] == "Depression Screen" }&.dig(:due_text)
  end

  def test_the_active_prescription_on_the_cover_sheet_is_the_patients_order
    active = RpmsRpc::Medication.cover_sheet(TWO).find { |m| m[:kind] == :prescription && m[:status] == "ACTIVE" }
    refute_nil active, SEED_CHANGED
    assert_equal "ASPIRIN", active[:name]
    assert_equal "#{TWO};DPT(", entry("100", active[:order_ien], ".02").dig(".02", :internal), "order #{active[:order_ien]} is the patient's"
    assert_equal [], RpmsRpc::Medication.cover_sheet(NOT_ON_FILE)
  end

  def test_address_and_phones_are_the_patients_fields
    filed = entry("2", ONE, ".111;.114;.115;.116;.131;.132;.133;.134")
    got = RpmsRpc::Patient.address_and_phones(ONE)
    assert_equal [ filed.dig(".111", :external) ], got[:street]
    assert_equal [ filed.dig(".114", :external), filed.dig(".115", :external) ], got.values_at(:city, :state)
    assert got[:zip].start_with?(filed.dig(".116", :external).to_s), "zip #{got[:zip]}"
    { home_phone: ".131", work_phone: ".132", email: ".133", cell_phone: ".134" }.each do |key, field|
      assert_equal filed.dig(field, :external).to_s, got[key].to_s, key.to_s
    end
    assert_nil RpmsRpc::Patient.address_and_phones(NOT_ON_FILE)
  end

  def test_user_context_and_keys_are_the_signed_on_users
    me = RpmsRpc::Authentication.user_context
    assert_equal client.duz.to_i, me[:duz]
    assert_equal entry("200", me[:duz], ".01").dig(".01", :external), me[:name]
    names = %w[PROVIDER ORES ORELSE OREMAS XUPROGMODE]
    flags = RpmsRpc::Authentication.keys_held(names)
    assert_equal RpmsRpc::Authentication.held_keys(names), flags.select { |_, held| held }.keys, "as ORWU NPHASKEY answers"
    assert_equal flags["PROVIDER"], me[:provider]
    assert_equal flags["ORES"] && flags["PROVIDER"], me[:can_sign]
    assert_equal "ORES", me[:order_key] if flags["ORES"]
    assert_equal "DEMO,DOCTOR", RpmsRpc::Authentication.user_context(12)[:name]
    assert_nil RpmsRpc::Authentication.user_context(NOT_ON_FILE)
  end

  def test_person_names_follow_the_name_asked_from
    got = RpmsRpc::Practitioner.names_from("PROF", max: 5)
    assert_equal 5, got.size, SEED_CHANGED
    assert_equal got.map { |p| p[:name] }.sort, got.map { |p| p[:name] }, "ascending"
    assert(got.all? { |p| p[:name] > "PROF" })
    got.each { |p| assert_equal entry("200", p[:ien], ".01").dig(".01", :external), p[:name] }
    holders = RpmsRpc::Practitioner.names_from("", key: "PROVIDER", max: 5)
    assert(holders.all? { |p| RpmsRpc::Authentication.keys_held([ "PROVIDER" ], duz: p[:ien])["PROVIDER"] }, holders.inspect)
  end

  def test_clinics_and_a_clinics_stop_code
    clinics = RpmsRpc::Location.clinics("DEMO", max: 3)
    assert_equal 3, clinics.size, SEED_CHANGED
    clinics.each do |clinic|
      filed = entry("44", clinic[:ien], ".01;2")
      assert_equal [ clinic[:name], "C" ], [ filed.dig(".01", :external), filed.dig("2", :internal) ]
    end
    stop = entry("44", 10, "8").dig("8", :internal)
    code = entry("40.7", stop, "1").dig("1", :internal)
    assert RpmsRpc::Location.stop_code?(10, code), "DEMO PRIMARY CARE's stop code #{code}"
    refute RpmsRpc::Location.stop_code?(10, code == "28" ? "13" : "28")
  end

  def test_an_exams_result_codes_are_the_results_it_allows
    got = RpmsRpc::ExamComponent.result_codes(34)
    refute_empty got, SEED_CHANGED
    assert_equal RpmsRpc::ExamComponent.results(34).sort, got.map { |r| r[:name] }.sort
    assert_equal [], RpmsRpc::ExamComponent.result_codes(99_999)
  end

  def test_a_visits_data_entry_load_is_that_visit
    load = RpmsRpc::Encounter.data_entry(ONE, 7)
    filed = entry("9000010", 7, ".01;.05;.22")
    assert_equal ONE.to_s, filed.dig(".05", :internal), SEED_CHANGED
    assert_equal RpmsRpc::FilemanDateParser.parse_datetime_or_date(filed.dig(".01", :internal)), load[:datetime]
    assert_equal filed.dig(".22", :internal).to_i, load[:location_ien]
    providers = listed("9000010.06", ".01;.03").select { |e| e[:pieces][1] == "7" }.map { |e| e[:pieces][0].to_i }
    assert_equal providers.sort, load[:items].select { |i| i[:type] == :provider }.map { |i| i[:ien] }.sort
    assert_nil RpmsRpc::Encounter.data_entry(ONE, 1), "visit 1 is DFN #{TWO}'s"
  end
end
