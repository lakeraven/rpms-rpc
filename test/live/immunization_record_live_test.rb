# frozen_string_literal: true

require_relative "live_helper"
require "rpms_rpc/api/immunization"
require "rpms_rpc/api/immunization_lot"
require "rpms_rpc/api/ddr_fileman"
require "rpms_rpc/api/encounter"
require "rpms_rpc/fileman_date_parser"

# Immunization.record files a dose on a visit through BGOVIMM SET
# (SET^BGOVIMM -> ADDEDIT^BIRPC3), the write VueCentric's immunization
# component makes, in CIAV VUECENTRIC (rpms-ux S-VIS-05.1). The spec opens an
# ambulatory visit, files a lot for the vaccine (the demo site holds none) with
# DDR FILER as the lot spec does, records the dose with that lot, a site and a
# volume, and reads it back twice: on the patient's history (Immunization.
# for_patient, BGOVIMM GET) and in the V IMMUNIZATION entry itself (DDR GETS
# ENTRY DATA), which names the visit. It also checks that what the package or
# the file refuses files nothing. The lot is filed INACTIVE afterwards.
#
# WRITES against a disposable local container only.
class ImmunizationRecordLiveTest < LiveSpec::Test
  runs_as :medical_assistant, :provider
  # Filed on the visit (V IMMUNIZATION .03) and on the patient's history.
  proves "S-VIS-05.1", whole_then: true
  writes!

  I = RpmsRpc::Immunization
  DFN = 99_902 # DEMO,PATIENT TWO
  LOCATION_IEN = 6
  # IMMUNIZATION (#9999999.14): Influenza, split virus, trivalent, injectable,
  # preservative, CVX 141, active on the demo image.
  VACCINE = 243
  MANUFACTURER = "100" # IMMUNIZATION MANUFACTURER (#9999999.04)
  V_IMMUNIZATION = RpmsRpc::Immunization::V_IMMUNIZATION_FILE

  def test_a_dose_recorded_with_its_lot_reads_back_on_the_visit_and_the_history
    visit = open_visit!
    lot = file_lot!
    begin
      result = I.record(dfn: DFN, visit_ien: visit, vaccine_ien: VACCINE, lot: lot, site: "Left Deltoid IM", volume: 0.5)
      assert result[:success], "Immunization.record answered #{result.inspect}"
      ien = result[:ien]

      dose = I.for_patient(DFN).find { |row| row[:ien] == ien.to_s }
      refute_nil dose, "Immunization.for_patient(#{DFN}) does not list V IMMUNIZATION #{ien}"
      assert_equal({ lot_number: @lot_number, site: "Left Deltoid IM", dose_quantity: 0.5, performer_duz: client.duz.to_s },
                   dose.slice(:lot_number, :site, :dose_quantity, :performer_duz))
      assert_match(/\AInfluenza, split virus, trivalent/, dose[:vaccine_display])

      fields = RpmsRpc::DdrFileman.gets_entry(file: V_IMMUNIZATION, iens: "#{ien},", fields: ".01;.02;.03;.05;.09;.11;1204", flags: "I")
                                  .fetch(:fields).transform_values { |value| value[:internal] }
      assert_equal({ ".01" => VACCINE.to_s, ".02" => DFN.to_s, ".03" => visit.to_s, ".05" => lot.to_s, ".09" => "LDI",
                     ".11" => ".5", "1204" => client.duz.to_s }, fields, "V IMMUNIZATION #{ien} as filed")
      puts "\n#{role}: V IMMUNIZATION #{ien} on visit #{visit}, lot #{@lot_number}, reads back on DFN #{DFN}'s history"
    ensure
      retire(lot)
    end
  end

  def test_the_same_vaccine_twice_on_one_visit_is_refused_and_files_nothing
    visit = open_visit!
    first = I.record(dfn: DFN, visit_ien: visit, vaccine_ien: VACCINE, site: "RDI", volume: "0.5")
    assert first[:success], "Immunization.record answered #{first.inspect}"

    again = I.record(dfn: DFN, visit_ien: visit, vaccine_ien: VACCINE, site: "RDI", volume: "0.5")
    refute again[:success], again.inspect
    assert_equal :refused, again[:error]
    assert_match(/already recorded\. #423\z/, again[:message], "the Immunization package's own refusal, with its code")
    on_visit = I.for_patient(DFN).count { |row| dose_on_visit?(row, visit) }
    assert_equal 1, on_visit, "visit #{visit} holds #{on_visit} doses after the refused second one"
  end

  def test_what_the_file_or_the_package_refuses_files_nothing
    visit = open_visit!
    before = newest(V_IMMUNIZATION)

    { { site: "LEFT ARM" } => :invalid_site, { volume: "abc" } => :invalid_volume,
      { visit_ien: 999_999_999 } => :refused }.each do |change, error|
      result = I.record(dfn: DFN, visit_ien: visit, vaccine_ien: VACCINE, site: "LDI", volume: "0.5", **change)
      refute result[:success], "#{change}: #{result.inspect}"
      assert_equal error, result[:error], "#{change}: #{result.inspect}"
      refute_empty result[:message].to_s, "#{change}: no reason given"
    end
    assert_equal before, newest(V_IMMUNIZATION), "a refused record added a V IMMUNIZATION entry"
  end

  private

  # A new ambulatory visit for the synthetic patient, on a past day no other
  # spec uses: the package refuses a second dose of a vaccine on one date.
  def open_visit!
    now = RpmsRpc::FilemanDateParser.parse_datetime(Array(client.call_rpc("ORWU DT", "NOW")).first.to_s)
    flunk "ORWU DT NOW did not yield a FileMan datetime" unless now
    days = LiveSpec.random.rand(30..3000)
    at = RpmsRpc::FilemanDateParser.format_datetime(now - (days * 86_400) - (LiveSpec.random.rand(0..59) * 60))
    made = RpmsRpc::Encounter.create(DFN, location_ien: LOCATION_IEN, datetime: at, service_category: "A", create: 1)
    flunk "Encounter.create for DFN #{DFN} answered #{made.inspect}" unless made && made[:success]
    made[:visit_ien]
  end

  def file_lot!
    @lot_number = "LIVESPEC-962-#{Time.now.strftime('%H%M%S')}"
    rows = { ".01" => @lot_number, ".02" => MANUFACTURER, ".03" => "0", ".04" => VACCINE.to_s,
             ".09" => "3271231", ".13" => "v" }.map do |field, value|
      { file: RpmsRpc::ImmunizationLot::FILE, field: field, iens: "+1,", value: value }
    end
    filed = RpmsRpc::DdrFileman.filer(mode: "ADD", rows: rows)
    assert filed && filed[:success], "DDR FILER could not file a lot: #{filed.inspect}"
    filed[:iens].fetch(1).to_i
  end

  def retire(lot)
    RpmsRpc::DdrFileman.filer(mode: "EDIT",
      rows: [ { file: RpmsRpc::ImmunizationLot::FILE, field: ".03", iens: "#{lot},", value: "1" } ])
    refute RpmsRpc::ImmunizationLot.find(lot)&.dig(:active), "lot #{lot} could not be filed INACTIVE again"
  end

  def dose_on_visit?(row, visit)
    got = RpmsRpc::DdrFileman.gets_entry(file: V_IMMUNIZATION, iens: "#{row[:ien]},", fields: ".01;.03", flags: "I")
    got[:fields].dig(".03", :internal) == visit.to_s && got[:fields].dig(".01", :internal) == VACCINE.to_s
  end

  def newest(file)
    listed = RpmsRpc::DdrFileman.lister(file: file, fields: ".01", flags: "IPB", max: "1", xref: "#")
    flunk "DDR LISTER on #{file} failed: #{listed.inspect}" if listed.nil? || listed[:error]
    listed[:entries].first&.dig(:ien).to_i
  end
end
