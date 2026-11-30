# frozen_string_literal: true

require_relative "live_helper"
require "rpms_rpc/api/ddr_fileman"
require "rpms_rpc/api/lab"
require "rpms_rpc/api/medication"
require "rpms_rpc/api/vital"
require "bigdecimal"

# Vital.latest_by_type (BEHOVM LIST), Vital.grid (BEHOVM GRID),
# Lab.result_date_range (ORWLRR NEWOLD), Lab.specimen and Lab.results (ORWLRR INTERIMG),
# Lab.cover_sheet_orders (BEHOLRCV LIST) and Medication.profile (BEHORXFN
# GETRXS). Each answer is checked against the file it reads with DDR:
# V MEASUREMENT (#9000010.01), LAB DATA (#63), ORDER (#100), PRESCRIPTION
# (#52) and PHARMACY PATIENT (#55). Read only.
#
# The pinned demo build has vitals for DFN 99902 and no lab data, lab order or
# medication for anyone, so the lab and medication reads prove the empty
# answer against the empty file; a build that files them is checked entry
# by entry (Lab.results against #63.04; on a container seeded as
# tools/captured_replies/lab-results.rb seeds one, that branch runs).
class LabVitalMedicationReadsLiveTest < LiveSpec::Test
  runs_as :provider
  DFN = 99_902 # DEMO,PATIENT TWO, the demo patient with vitals on the pinned build

  def test_latest_vitals_read_back_against_v_measurement
    latest = RpmsRpc::Vital.latest_by_type(DFN)
    refute_empty latest, "BEHOVM LIST answered no vital for DFN #{DFN}: is this the pinned image?"
    latest.each do |row|
      fields = entry("9000010.01", row[:measurement_ien], ".01;.02;.04")
      assert_equal DFN.to_s, fields.dig(".02", :internal), "V MEASUREMENT #{row[:measurement_ien]} is the patient's"
      assert row[:value].start_with?(as_shown(fields.dig(".04", :external), row[:value])), "#{row.inspect} reads .04 #{fields['.04'].inspect}"
    end
    assert_equal latest.size, latest.map { |r| r[:abbreviation] }.uniq.size, "one row per vital type"
    assert_empty RpmsRpc::Vital.latest_by_type(999_999_999)
  end

  def test_the_grid_lists_every_measurement_against_its_vital_type
    grid = RpmsRpc::Vital.grid(DFN)
    refute_empty grid[:vitals], "BEHOVM GRID listed no vital type"
    refute_empty grid[:results], "BEHOVM GRID answered no result for DFN #{DFN}"
    grid[:results].each do |result|
      fields = entry("9000010.01", result[:measurement_ien], ".01;.02;.04")
      assert_equal DFN.to_s, fields.dig(".02", :internal)
      assert_equal as_shown(fields.dig(".04", :external), result[:value]), result[:value], "the grid value is V MEASUREMENT .04"
      assert_includes grid[:vitals].map { |v| v[:abbreviation] }, result[:abbreviation]
    end
    latest = RpmsRpc::Vital.latest_by_type(DFN).map { |r| r[:measurement_ien] }
    assert_empty latest - grid[:results].map { |r| r[:measurement_ien] }, "every latest measurement is on the grid"

    metric = RpmsRpc::Vital.grid(DFN, metric: 1)
    assert_equal grid[:results].map { |r| r[:measurement_ien] }, metric[:results].map { |r| r[:measurement_ien] }
    assert_equal "cm", metric[:vitals].find { |v| v[:abbreviation] == "HT" }&.fetch(:units), "metric: 1 reports height in cm"
  end

  def test_lab_reads_against_lab_data
    lab_patients = listed("63", ".02;.03")
    if lab_patients.empty?
      assert_equal({ newest: nil, oldest: nil }, RpmsRpc::Lab.result_date_range(DFN), "#63 is empty, so ORWLRR NEWOLD answers ^")
      assert_nil RpmsRpc::Lab.specimen(DFN)
      assert_nil RpmsRpc::Lab.specimen(DFN, from: "3000101", direction: :newer)
      assert_empty RpmsRpc::Lab.results(DFN, from: Date.new(2000, 1, 1)), "#63 is empty, so ORWLRR INTERIMG lists nothing"
      return
    end

    row = lab_patients.find { |r| r[:pieces][0] == "2" } # PARENT FILE 2: a patient
    flunk "#63 has entries but none for a patient: #{lab_patients.first(3).inspect}" unless row
    dfn = row[:pieces][1].to_i
    range = RpmsRpc::Lab.result_date_range(dfn)
    refute_nil range[:newest], "#63 #{row[:ien]} is DFN #{dfn}'s"
    results_match_lab_data(dfn, row[:ien], range)
  end

  # LIST^ORQOR1 walks display group LAB and its member groups, so the
  # check is the patient side: a patient with no order on #100 lists
  # none, and every listed order is one of the patient's.
  def test_lab_cover_sheet_orders_are_the_patients_orders
    own = listed("100", ".02").select { |r| r[:pieces][0] == "#{DFN};DPT(" }.map { |r| r[:ien].to_i }
    orders = RpmsRpc::Lab.cover_sheet_orders(DFN)
    if own.empty?
      assert_empty orders, "DFN #{DFN} has no order on #100, so BEHOLRCV LIST answers ^No orders found."
    else
      assert_empty orders.map { |o| o[:order_id].to_i } - own, "each listed order is one of the patient's"
    end
  end

  def test_the_medication_profile_against_prescription_and_pharmacy_patient
    profile = RpmsRpc::Medication.profile(DFN)
    if listed("52", ".01").empty? && listed("55", ".01").empty?
      assert_empty profile, "#52 and #55 are empty, so OCL^PSOORRL finds no medication"
      assert_empty RpmsRpc::Medication.profile(DFN, days: 3650)
      return
    end

    profile.each do |med|
      assert_includes %w[OP UD IV NV], med[:type], med.inspect
      refute_empty med[:name].to_s
    end
  end

  private

  # V MEASUREMENT .04 as BEHOVM shows it: rounded to the vital type's fraction
  # digits (ROUND^BEHOVM, +$J(VAL,0,SD), BEHOVM.m:289-291), so when the value
  # shown has fewer fraction digits than the one filed, it is the filed one
  # rounded to that many. A seed value has no more digits than BEHOVM shows. A
  # BMI is filed unrounded (W/H, BMISAVE^BEHOVM4, CALCBMIW^BEHOVM5), so once a
  # spec takes a weight for this patient its BMI is stored as
  # 22.9572540777734616 and shown as 22.96.
  def as_shown(stored, shown)
    stored = stored.to_s.strip
    filed = stored[/\A-?\d+\.(\d+)\z/, 1]
    match = shown.to_s.match(/\A-?\d+(?:\.(\d+))?\z/)
    return stored unless filed && match && match[1].to_s.size < filed.size

    BigDecimal(stored).round(match[1].to_s.size, BigDecimal::ROUND_HALF_UP).to_s("F").delete_suffix(".0")
  end

  # Lab.results over the patient's whole range: each listed specimen is a
  # #63.04 entry whose DATE REPORT COMPLETED is set, its accession and
  # specimen read back, released at that time, newest first; every
  # completed entry is listed. With no to: (results) or from: (specimen),
  # the read runs through the server's today (ORWU DT), not this process's,
  # so a specimen collected on the server's today is read when this
  # process's date is behind the server's (rpms-rpc#741).
  def results_match_lab_data(dfn, lrdfn, range)
    oldest = range[:oldest] || range[:newest]
    from = Date.new(oldest.year, oldest.month, oldest.day)
    results = RpmsRpc::Lab.results(dfn, from: from, to: Date.new(range[:newest].year, range[:newest].month, range[:newest].day))
    assert_equal results, RpmsRpc::Lab.results(dfn, from: from), "Lab.results with no to: reads through the server's today"
    newest = RpmsRpc::Lab.specimen(dfn)
    refute_nil newest, "Lab.specimen with no from: reads the newest specimen (rpms-rpc#840)"
    assert_equal results.first.except(:released_at, :status), newest, "the default specimen is the newest result"
    entries = RpmsRpc::DdrFileman.lister(file: "63.04", iens: ",#{lrdfn},", fields: ".01;.03;.05;.06", flags: "IP", max: "200")
    flunk "DDR LISTER on 63.04 failed: #{entries.inspect}" if entries.nil? || entries[:error]
    completed = entries[:entries].reject { |e| e[:pieces][1].to_s.empty? }
    assert_equal completed.size, results.count { |s| s[:area] == "CH" }, "one result per completed #63.04 entry"
    assert_equal results.map { |s| s[:collected_at] }.sort.reverse, results.map { |s| s[:collected_at] }, "newest first"
    results.each do |s|
      on_file = completed.find { |e| RpmsRpc::FilemanDateParser.parse_datetime_or_date(e[:pieces][0]) == s[:collected_at] }
      flunk "#{s.slice(:collected_at, :accession).inspect} is no completed #63.04 entry" unless on_file
      assert_equal [ on_file[:pieces][2].to_i, on_file[:pieces][3] ], [ s[:specimen_ien], s[:accession] ]
      assert_equal :final, s[:status]
      completed = RpmsRpc::FilemanDateParser.parse_datetime_or_date(on_file[:pieces][1])
      assert_equal completed - completed.sec, s[:released_at], "released_at is #63.04 .03 to the minute (rpms-rpc#844)"
    end
  end

  def listed(file, fields)
    got = RpmsRpc::DdrFileman.lister(file: file, fields: fields, flags: "IP", max: "200")
    flunk "DDR LISTER on #{file} failed: #{got.inspect}" if got.nil? || got[:error]
    got[:entries]
  end

  def entry(file, ien, fields)
    got = RpmsRpc::DdrFileman.gets_entry(file: file, iens: "#{ien},", fields: fields, flags: "IE")
    flunk "DDR GETS on #{file} #{ien} failed: #{got.inspect}" if got.nil? || got[:error] || got[:fields].empty?
    got[:fields]
  end
end
