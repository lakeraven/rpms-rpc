# frozen_string_literal: true

require_relative "live_helper"
require "rpms_rpc/api/patient"
require "rpms_rpc/api/patient_selection"

# PatientSelection.find finds a patient the way VueCentric's patient selection
# does (BEHOPTPL), by whatever the clinician has in hand, and lists each with the
# identifiers BEHOPTCX PTINFO gives (S-CHT-01.1). The demo build's
# DEMO,PATIENT TWO is DFN 99902, HRN 99902, male, born 1985-05-05, SSN ending
# 0505. It reads only.
class PatientSelectionLiveTest < LiveSpec::Test
  runs_as :provider
  proves "S-CHT-01.1"
  DEMO_TWO = { dfn: 99_902, name: "DEMO,PATIENT TWO", dob: Date.new(1985, 5, 5), sex: "M", hrn: "99902", sensitive: false }.freeze
  def dfns(text) = RpmsRpc::PatientSelection.find(text).map { |row| row[:dfn] }

  def test_a_last_name_lists_the_patients_whose_names_begin_with_it
    rows = RpmsRpc::PatientSelection.find("DEMO")

    assert_includes rows, DEMO_TWO
    assert rows.all? { |row| row[:name].start_with?("DEMO") }, rows.inspect
  end

  def test_a_whole_name_finds_that_patient
    assert_includes dfns("DEMO,PATIENT TWO"), 99_902
  end

  def test_a_health_record_number_finds_the_patient
    assert_includes dfns("99902"), 99_902
  end

  def test_the_last_four_of_the_ssn_alone_or_after_the_initial_finds_the_patient
    assert_includes dfns("0505"), 99_902
    assert_includes dfns("D0505"), 99_902
  end

  def test_a_date_of_birth_as_typed_or_iso_finds_the_patient
    assert_includes dfns("5/5/1985"), 99_902
    assert_includes dfns("1985-05-05"), 99_902
  end

  def test_every_lookup_lists_the_patient_with_date_of_birth_sex_and_hrn_and_no_ssn
    %w[DEMO 99902 5/5/1985 0505 D0505].each do |query|
      rows = RpmsRpc::PatientSelection.find(query)

      assert_includes rows, DEMO_TWO, "#{query} lists DEMO,PATIENT TWO with his identifiers"
      rows.each do |row|
        assert_equal %i[dfn name dob sex hrn sensitive], row.keys, "#{query}: #{row.inspect}"
        assert_kind_of Date, row[:dob], "#{query}: #{row.inspect}"
        assert_includes %w[M F], row[:sex], "#{query}: #{row.inspect}"
      end
    end
  end

  # A sensitive record is listed with what PTINFO shows this user, the same
  # identifiers the chart banner reads, and flagged so the host runs the stock
  # warning before it opens the chart (#946). TANGO,MARLOWE is the demo build's
  # sensitive record.
  def test_a_sensitive_record_is_listed_with_what_ptinfo_shows_and_flagged
    row = RpmsRpc::PatientSelection.find("TANGO").find { |r| r[:dfn] == 990_020 }
    banner = RpmsRpc::Patient.brief_header(990_020)

    refute_nil row, "TANGO,MARLOWE is listed"
    assert_equal true, row[:sensitive]
    assert_equal banner.values_at(:dob, :sex, :mrn), row.values_at(:dob, :sex, :hrn)
  end

  def test_no_match_is_an_empty_list
    assert_equal [], RpmsRpc::PatientSelection.find("2/14/2010")
    assert_equal [], RpmsRpc::PatientSelection.find("ZZZZNOBODY")
  end
end
