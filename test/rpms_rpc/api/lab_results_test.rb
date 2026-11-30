# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/lab"
require_relative "../captured_replies"

# Lab.results reads a patient's resulted specimens over a date range by
# stepping ORWLRR INTERIMG older (rpms-rpc#732). Each test replays a flow
# the gem ran as PROVIDER,TEST on the pinned build, on synthetic lab data
# its capture setup filed (test/fixtures/captured_replies/lab-results.yml,
# spec tools/captured_replies/lab-results.rb), and checks the gem sent
# exactly the recorded calls. Proven live in
# test/live/lab_vital_medication_reads_live_test.rb.
class LabResultsTest < Minitest::Test
  SLUG = "lab-results"
  FROM = Date.new(2026, 10, 1)
  TO = Date.new(2026, 11, 19)

  def teardown
    RpmsRpc.reset!
  end

  def replay(flow, script = CapturedReplies.flow_script(SLUG, flow))
    @client = CapturedReplies::ReplayCiaClient.new(script)
    RpmsRpc.configure { |cfg| cfg.client = @client }
  end

  def sent = @client.calls.reject { |c| c[:rpc] == :create_context }.map { |c| [ c[:rpc], c[:params] ] }

  def test_the_range_lists_released_specimens_newest_first
    replay("in_range")

    got = RpmsRpc::Lab.results(990_031, from: FROM, to: TO)

    assert_equal [ Time.new(2026, 11, 10, 9, 15), Time.new(2026, 11, 7, 10, 0), Time.new(2026, 11, 3, 8, 30) ], got.map { |s| s[:collected_at] }
    newest = got.first
    assert_equal [ "CH", 70, "BLOOD", "CH 1110 2", "PROVIDER,TEST", :final, Time.new(2026, 11, 10, 12, 0) ],
                 newest.values_at(:area, :specimen_ien, :specimen, :accession, :provider, :status, :released_at)
    assert_equal [ { test_ien: 2_096_008, name: "_COVID-19(Abbott ID NOW)", value: "COVID-19 Negative", flag: nil, units: nil, range: nil, loinc: nil },
                   { test_ien: 2_096_016, name: "POC GLUCOSE", value: "96", flag: nil, units: "mg/dL", range: "70 - 110", loinc: "2340-8" } ],
                 newest[:tests]
    assert_equal "142", got.last[:tests].first[:value]
    assert_equal CapturedReplies.flow_calls(SLUG, "in_range"), sent
  end

  # The walk starts the day after +to+, steps from each header's own
  # COLLECTED, and stops at the first specimen before +from+.
  def test_the_walk_steps_from_each_collected_date_and_stops_before_from
    replay("in_range")

    RpmsRpc::Lab.results(990_031, from: FROM, to: TO)

    assert_equal [ "3261120", "3261110.0915", "3261107.1", "3261103.083" ], sent.map { |_, params| params[1] }
  end

  def test_a_patient_with_no_lab_data_has_no_results
    replay("no_lab_data")

    assert_empty RpmsRpc::Lab.results(4, from: FROM, to: TO)
    assert_equal CapturedReplies.flow_calls(SLUG, "no_lab_data"), sent
  end

  def test_a_bad_dfn_or_range_sends_nothing
    replay("no_lab_data")

    assert_empty RpmsRpc::Lab.results("4^1", from: FROM, to: TO)
    assert_empty RpmsRpc::Lab.results(4, from: TO, to: FROM)
    assert_empty RpmsRpc::Lab.results(4, from: "3261001", to: TO)
    assert_empty sent
  end

  # GRID^LR7OGMG writes the released line with $$FMTE^XLFDT(.., "5MPZ"),
  # which pads month and day but not the hour (rpms-rpc#844), and writes the
  # date alone when DATE REPORT COMPLETED has no time. The captured
  # specimens released at 9:12 AM and on 11/07/2026 read as final.
  def test_a_one_digit_hour_or_a_date_alone_reads_as_released
    replay("in_range")

    got = RpmsRpc::Lab.results(990_031, from: FROM, to: TO)

    assert_equal [ [ "CH 1110 2", :final, Time.new(2026, 11, 10, 12, 0) ], [ "CH 1107 2", :final, Time.new(2026, 11, 7) ],
                   [ "CH 1103 1", :final, Time.new(2026, 11, 3, 9, 12) ] ],
                 got.map { |s| s.values_at(:accession, :status, :released_at) }
  end

  # GRID^LR7OGMG writes the released line from DATE REPORT COMPLETED, blank
  # when it is unset (an accessioned test still in the lab). The captured
  # newest specimen with that line blanked reads as pending.
  def test_a_specimen_with_no_released_date_is_pending
    script = CapturedReplies.flow_script(SLUG, "in_range")
    script["ORWLRR INTERIMG"][0] = script["ORWLRR INTERIMG"][0].sub("11/10/2026 12:00 PM".b, "".b)
    replay("in_range", script)

    newest = RpmsRpc::Lab.results(990_031, from: FROM, to: TO).first

    assert_equal [ :pending, nil ], newest.values_at(:status, :released_at)
  end

  # The captured newest specimen with its released line in the
  # $$FMTE^XLFDT(.., "M") shape of the VA line GRID^LR7OGMG has commented
  # out: a released line the gem cannot read raises instead of reading as
  # pending.
  def test_a_released_line_it_cannot_read_raises
    script = CapturedReplies.flow_script(SLUG, "in_range")
    script["ORWLRR INTERIMG"][0] = script["ORWLRR INTERIMG"][0].sub("11/10/2026 12:00 PM".b, "Nov 10, 2026@12:00".b)
    replay("in_range", script)

    assert_raises(RpmsRpc::Client::RpcError) { RpmsRpc::Lab.results(990_031, from: FROM, to: TO) }
  end

  # The captured newest specimen with its header's AREA corrupted: a row
  # the gem cannot read raises instead of becoming an empty result.
  def test_a_header_it_cannot_read_raises
    script = CapturedReplies.flow_script(SLUG, "in_range")
    script["ORWLRR INTERIMG"][0] = script["ORWLRR INTERIMG"][0].sub("^CH^".b, "^ZZ^".b)
    replay("in_range", script)

    assert_raises(RpmsRpc::Client::RpcError) { RpmsRpc::Lab.results(990_031, from: FROM, to: TO) }
  end

  # Lab.results with no to: walks from the day after the server's today,
  # read with ORWU DT, not this process's (rpms-rpc#741). The capture's
  # server answered 3261130.065028 while the capturing workstation's date
  # was 2026-11-29, so the walk started at 3261201.
  def test_results_with_no_to_walks_from_the_day_after_the_servers_today
    replay("results_default_to")

    got = RpmsRpc::Lab.results(990_031, from: FROM)

    assert_equal [ "CH 1110 2", "CH 1107 2", "CH 1103 1" ], got.map { |s| s[:accession] }
    assert_equal [ "ORWU DT", [ "NOW", "TS" ] ], sent.first
    assert_equal [ "990031", "3261201", "1", "1" ], sent[1][1]
    assert_equal CapturedReplies.flow_calls(SLUG, "results_default_to"), sent
  end

  # Lab.specimen with no from: asks from tomorrow (rpms-rpc#840): a blank
  # DATE1 is inverse date 9999999 to SELECT^LR7OGM, and nothing is older
  # than that. Tomorrow is the day after the server's today, read with ORWU
  # DT (rpms-rpc#741): a workstation whose date is behind the server's
  # would miss a specimen collected on the server's today. The capture's
  # server answered 3261130.065029 on a workstation dated 2026-11-29, so
  # the gem sent 3261201.
  def test_specimen_with_no_from_reads_the_newest_specimen
    replay("specimen_default")

    got = RpmsRpc::Lab.specimen(990_031)

    assert_equal [ "CH", Time.new(2026, 11, 10, 9, 15), "CH 1110 2" ], got.values_at(:area, :collected_at, :accession)
    assert_equal [ "COVID-19 Negative", "96" ], got[:tests].map { |t| t[:value] }
    assert_equal [ [ "ORWU DT", [ "NOW", "TS" ] ], [ "ORWLRR INTERIMG", [ "990031", "3261201", "1", "1" ] ] ], sent
    assert_equal CapturedReplies.flow_calls(SLUG, "specimen_default"), sent
  end

  def test_specimen_with_no_from_is_nil_for_a_patient_with_no_lab_data
    replay("specimen_no_lab_data")

    assert_nil RpmsRpc::Lab.specimen(4)
    assert_equal [ "ORWU DT", "ORWLRR INTERIMG" ], sent.map(&:first)
  end

  # The newest specimen answered twice: a reply that does not step older
  # raises rather than loop.
  def test_a_reply_that_does_not_step_older_raises
    script = CapturedReplies.flow_script(SLUG, "in_range")
    script["ORWLRR INTERIMG"][1] = script["ORWLRR INTERIMG"][0]
    replay("in_range", script)

    assert_raises(RpmsRpc::Client::RpcError) { RpmsRpc::Lab.results(990_031, from: FROM, to: TO) }
  end
end
