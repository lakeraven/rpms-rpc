# frozen_string_literal: true

require_relative "live_helper"
require "rpms_rpc/api/measurement"

# Measurement.find reads one V MEASUREMENT with DDR GETS ENTRY DATA, which
# takes the IEN alone, so find lists the patient's V MEASUREMENTs first (DDR
# LISTER on the file's patient index) and reads only one on that list
# (rpms-rpc#919). The IENs come from each demo patient's own vitals
# (Measurement.latest, BGOVMSR LAST), not written down here. for_visit reads
# the visit's patient (BEHOENCX GETVISIT) before its rows. Reads only.
class MeasurementFindLiveTest < LiveSpec::Test
  runs_as :provider
  DFN = 4 # DEMO,PATIENT ONE: the seed's vitals, on visit 6
  OTHER_DFN = 99_902 # DEMO,PATIENT TWO

  def test_find_answers_each_of_the_patients_own_measurements
    own_iens.each do |ien|
      row = RpmsRpc::Measurement.find(DFN, ien)

      refute_nil row, "Measurement.find(#{DFN}, #{ien}) answered nil for one of the patient's own measurements"
      assert_equal [ ien, DFN ], row.values_at(:measurement_ien, :patient_dfn)
      refute_nil row[:type], "Measurement.find(#{DFN}, #{ien}) names no type: #{row.inspect}"
    end
  end

  def test_find_does_not_answer_another_patients_measurement
    other = Array(RpmsRpc::Measurement.latest(OTHER_DFN)).map { |row| row[:measurement_ien] }
    foreign = own_iens - other
    refute_empty foreign, "DFN #{OTHER_DFN} lists every measurement DFN #{DFN} does: nothing to prove the guard on"

    foreign.each do |ien|
      assert_nil RpmsRpc::Measurement.find(OTHER_DFN, ien), "Measurement.find(#{OTHER_DFN}, #{ien}) answered DFN #{DFN}'s measurement"
    end
  end

  # Measurement.for_visit reads with BGOVMSR GET, which takes the visit alone,
  # so it reads the visit's patient first (BEHOENCX GETVISIT) and answers only
  # the requested patient's visit.
  def test_for_visit_answers_only_the_patients_own_visit
    visits = Array(RpmsRpc::Measurement.latest(DFN)).map { |row| row[:visit_ien] }.compact.uniq
    refute_empty visits, "DFN #{DFN}'s vitals name no visit: the demo build seeds its vitals on visit 6"

    visits.each do |visit|
      rows = RpmsRpc::Measurement.for_visit(DFN, visit)
      refute_empty Array(rows), "Measurement.for_visit(#{DFN}, #{visit}) answered #{rows.inspect} for the patient's own visit"
      assert_nil RpmsRpc::Measurement.for_visit(OTHER_DFN, visit), "Measurement.for_visit(#{OTHER_DFN}, #{visit}) answered DFN #{DFN}'s visit"
    end
  end

  def test_find_sends_nothing_without_a_patient_and_an_ien
    [ [ nil, 8 ], [ 0, 8 ], [ DFN, nil ], [ DFN, "8x" ] ].each do |dfn, ien|
      assert_nil RpmsRpc::Measurement.find(dfn, ien), "Measurement.find(#{dfn.inspect}, #{ien.inspect})"
    end
  end

  private

  def own_iens
    rows = Array(RpmsRpc::Measurement.latest(DFN))
    refute_empty rows, "DFN #{DFN} has no vitals: the demo build seeds its vitals on visit 6"
    rows.map { |row| row[:measurement_ien] }
  end
end
