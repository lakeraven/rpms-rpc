# frozen_string_literal: true

require_relative "live_helper"
require "rpms_rpc/api/ddr_fileman"
require "rpms_rpc/api/emergency_room"
require "rpms_rpc/api/patient"
require "rpms_rpc/fileman_date_parser"
require "rpms_rpc/server_clock"

# EmergencyRoom.visit reads an ER VISIT (#9009080) back through DDR GETS ENTRY
# DATA (rpms-rpc#747). The build ships no ER visit, and the stock AMER screens
# that file one stop on YottaDB at discharge (openrpms#1254), so the spec files
# one through DDR FILER, the path openrpms#1255 proves stores an ER VISIT, then
# reads it back typed. A visit asked for under another patient, and an IEN the
# build does not have, read as nil.
#
# WRITES against a disposable local container only.
class ErVisitLiveTest < LiveSpec::Test
  runs_as :provider
  writes!

  DFN = 990_012       # LIMA,REESE, a synthetic seed patient; unused by other live specs
  OTHER_DFN = 990_013 # MIKE,SKYLER
  DFN_NON_CANONICAL = 990_014 # NOVEMBER,ROWAN, a synthetic seed patient; filed with a raw .01 (trailing zeros)
  DFN_TOMORROW = 990_018      # ROMEO,FINLEY, a synthetic seed patient; admitted tomorrow
  VISIT_TYPE = 3      # ER OPTIONS (#9009083) UNSCHEDULED
  PRIVATE_VEHICLE = 176
  HOME = 164

  def fm(time) = RpmsRpc::FilemanDateParser.format_datetime(time)

  def test_an_er_visit_filed_on_the_build_reads_back_typed
    refute_nil RpmsRpc::Patient.find(DFN), "DFN #{DFN} must exist on this disposable container's seed data"
    arrived = minute(RpmsRpc::ServerClock.now - 3600)
    triaged = arrived + 720
    departed = arrived + 5700
    ien = file_visit(".01" => fm(arrived), ".02" => DFN, ".05" => VISIT_TYPE, ".25" => PRIVATE_VEHICLE,
                     "1" => "CHEST PAIN", ".24" => 2, ".07" => client.duz, "12.2" => fm(triaged),
                     "6.1" => HOME, "6.2" => fm(departed))

    visit = RpmsRpc::EmergencyRoom.visit(dfn: DFN, visit_ien: ien)

    refute_nil visit, "ER VISIT #{ien} did not read back for DFN #{DFN}"
    assert_equal ien, visit[:ien]
    assert_equal DFN, visit[:dfn]
    assert_equal arrived, visit[:arrived_at]
    assert_equal({ ien: PRIVATE_VEHICLE, name: "PRIVATE VEHICLE/WALK IN" }, visit[:mode_of_transport])
    assert_equal({ ien: VISIT_TYPE, name: "UNSCHEDULED" }, visit[:visit_type])
    assert_equal "CHEST PAIN", visit[:presenting_complaint]
    assert_equal 2, visit[:esi]
    assert_equal client.duz.to_i, visit.dig(:triage_nurse, :ien)
    assert_equal triaged, visit[:triage_nurse_at]
    assert_equal({ ien: HOME, name: "HOME" }, visit[:disposition])
    assert_equal departed, visit[:departed_at]
    assert_nil visit[:pcc_visit_ien], "a FileMan-filed ER VISIT carries no PCC visit (openrpms#1255)"

    assert_nil RpmsRpc::EmergencyRoom.visit(dfn: OTHER_DFN, visit_ien: ien), "another patient's ER visit must not read back"
    assert_nil RpmsRpc::EmergencyRoom.visit(dfn: DFN, visit_ien: 999_999_999), "an IEN the build does not have reads as nil"
  end

  # rpms-rpc#1059: the visits admitted today are listed through two DDR LISTER
  # walks of the B index of .01 (numbers by PART, then string subscripts from
  # "<day>."), in admission order, each read back as EmergencyRoom.visit reads it.
  # A visit admitted tomorrow is filed first, so the string-subscript visit must
  # be found past a later day's number.
  def test_visits_on_lists_the_visits_admitted_on_a_date
    today = RpmsRpc::ServerClock.today
    now = RpmsRpc::ServerClock.now
    start_of_day = Time.new(today.year, today.month, today.day, 0, 0, 0)
    skip "server time is within 15 minutes after midnight; nothing can be filed today yet" if now - start_of_day < 900
    arrived = [ minute(now - 7200), start_of_day + 60 ].max # an hour or two ago, but still today
    departed = minute(arrived + [ 60, ((minute(now) - arrived) / 2).to_i ].max)
    departed = minute(now) if departed > now
    # A .01 filed raw, with trailing zeros: a string subscript in the B index, at a minute
    # ending in 0, before now and on today.
    raw_arrived = Time.new(today.year, today.month, today.day, 0, 10, 0)
    yesterday = today - 1
    yesterday_arrival = Time.new(yesterday.year, yesterday.month, yesterday.day, 14, 10, 0)
    tomorrow = today + 1
    tomorrow_arrival = Time.new(tomorrow.year, tomorrow.month, tomorrow.day, 9, 15, 0) # canonical: 9:15

    todays = file_visit(".01" => canonical_fm(arrived), ".02" => DFN, ".05" => VISIT_TYPE,
                        "1" => "CHEST PAIN", "6.1" => HOME, "6.2" => canonical_fm(departed))
    non_canonical = file_visit(".01" => fm(raw_arrived), ".02" => DFN_NON_CANONICAL, ".05" => VISIT_TYPE,
                               "1" => "FEVER")
    # A date-only .01 (the day itself): LIST^DIC starts after FROM, so the numbers walk is
    # sent FROM the day before to list it.
    date_only = file_visit(".01" => RpmsRpc::FilemanDateParser.format_date(today), ".02" => DFN,
                           ".05" => VISIT_TYPE, "1" => "HEADACHE")
    tomorrows = file_visit(".01" => canonical_fm(tomorrow_arrival), ".02" => DFN_TOMORROW, ".05" => VISIT_TYPE,
                           "1" => "SORE THROAT")
    yesterdays = file_visit(".01" => canonical_fm(yesterday_arrival), ".02" => OTHER_DFN, ".05" => VISIT_TYPE,
                            "1" => "ANKLE PAIN")

    visits = RpmsRpc::EmergencyRoom.visits_on(date: today)

    listed = visits.find { |v| v[:ien] == todays }
    refute_nil listed, "visits_on(#{today}) did not list ER VISIT #{todays}"
    assert_equal DFN, listed[:dfn]
    string_row = visits.find { |v| v[:ien] == non_canonical }
    refute_nil string_row, "visits_on(#{today}) did not list ER VISIT #{non_canonical}, filed with a non-canonical .01"
    assert_equal DFN_NON_CANONICAL, string_row[:dfn]
    assert_equal departed, listed[:departed_at]
    date_only_row = visits.find { |v| v[:ien] == date_only }
    refute_nil date_only_row, "visits_on(#{today}) did not list ER VISIT #{date_only}, filed with a date-only .01"
    assert_equal DFN, date_only_row[:dfn]
    ours = visits.select { |v| [ todays, non_canonical ].include?(v[:ien]) }
    arrivals = ours.map { |v| v[:arrived_at] }
    refute_includes arrivals, nil, "rows filed by this test must read back with an arrival time"
    assert_equal arrivals.sort, arrivals, "visits_on must list this test's rows in non-decreasing arrived_at order"
    refute(visits.any? { |v| v[:ien] == tomorrows }, "tomorrow's ER VISIT #{tomorrows} must not be listed")
    refute(visits.any? { |v| v[:ien] == yesterdays }, "yesterday's ER VISIT #{yesterdays} must not be listed")
    visits.each do |row|
      assert_equal RpmsRpc::EmergencyRoom.visit(dfn: row[:dfn], visit_ien: row[:ien]), row
    end

    # The build ships no ER visit and no other spec files one in 1990.
    assert_equal [], RpmsRpc::EmergencyRoom.visits_on(date: Date.new(1990, 1, 1))
  end

  private

  # A FileMan date/time with no trailing zeros in the fraction (3261220.141,
  # not 3261220.1410): a .01 filed with trailing zeros is a string subscript
  # that sorts after every number in the B index.
  def canonical_fm(time)
    value = fm(time)
    value.include?(".") ? value.sub(/0+\z/, "").sub(/\.\z/, "") : value
  end

  def minute(time) = Time.new(time.year, time.month, time.day, time.hour, time.min, 0)

  def file_visit(values)
    rows = values.map { |field, value| { file: "9009080", field: field, iens: "+1,", value: value.to_s } }
    filed = RpmsRpc::ContextScope.scoped(client, RpmsRpc::EmergencyRoom::CONTEXT) do
      RpmsRpc::DdrFileman.filer(mode: "ADD", rows: rows)
    end
    flunk "setup: DDR FILER did not file the ER visit: #{filed.inspect}" unless filed&.dig(:success)
    Integer(filed[:iens].fetch(1))
  end
end
