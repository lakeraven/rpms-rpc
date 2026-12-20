# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/emergency_room"
require_relative "../captured_replies"

# EmergencyRoom.visit reads one ER VISIT (#9009080) back from the build
# (rpms-rpc#747). Each test replays a flow the gem ran as PROVIDER,TEST on a
# throwaway container (test/fixtures/captured_replies/er-visit.yml).
class EmergencyRoomTest < Minitest::Test
  Er = RpmsRpc::EmergencyRoom
  SLUG = "er-visit"

  def teardown
    RpmsRpc.reset!
  end

  def replay(flow, script = CapturedReplies.flow_script(SLUG, flow))
    @client = CapturedReplies::ReplayCiaClient.new(script)
    RpmsRpc.configure { |cfg| cfg.client = @client }
  end

  def sent = @client.calls.reject { |c| c[:rpc] == :create_context }.map { |c| [ c[:rpc], c[:params] ] }
  def visit_ien = Integer(CapturedReplies.flow(SLUG, "on_file").first.dig("inputs", 0, "IENS").delete(","))

  def test_an_er_visit_comes_back_typed_with_arrival_mode_triage_and_disposition
    replay("on_file")

    visit = Er.visit(dfn: 4, visit_ien: visit_ien)

    assert_equal({ ien: visit_ien, dfn: 4, arrived_at: Time.new(2026, 11, 19, 21, 40, 0), pcc_visit_ien: nil,
                   visit_type: { ien: 3, name: "UNSCHEDULED" },
                   mode_of_transport: { ien: 176, name: "PRIVATE VEHICLE/WALK IN" },
                   presenting_complaint: "CHEST PAIN", esi: 2, ed_provider: nil,
                   triage_nurse: { ien: visit[:triage_nurse][:ien], name: "PROVIDER,TEST" },
                   triage_nurse_at: Time.new(2026, 11, 19, 21, 52, 0),
                   disposition: { ien: 164, name: "HOME" }, departed_at: Time.new(2026, 11, 19, 23, 15, 0),
                   transfer_to: nil }, visit)
    assert_equal CapturedReplies.flow_calls(SLUG, "on_file"), sent
  end

  def test_another_patients_er_visit_is_nil
    replay("other_patient")

    assert_nil Er.visit(dfn: 5, visit_ien: visit_ien)
  end

  def test_an_er_visit_the_build_does_not_have_is_nil
    replay("not_on_file")

    assert_nil Er.visit(dfn: 4, visit_ien: 999_999)
  end

  def test_an_id_that_is_not_a_positive_integer_sends_nothing
    replay("on_file")

    [ nil, 0, -4, "4 OR 1", "" ].each do |bad|
      assert_raises(ArgumentError) { Er.visit(dfn: bad, visit_ien: 1) }
      assert_raises(ArgumentError) { Er.visit(dfn: 4, visit_ien: bad) }
    end
    assert_empty sent
  end

  # --- EmergencyRoom.visits_on(date:) (rpms-rpc#1059) ----------------------
  # The visits admitted on a date, listed through DDR LISTER over #9009080 and
  # read back one by one with EmergencyRoom.visit. Replays
  # test/fixtures/captured_replies/er-visits-on-date.yml.

  VISITS_SLUG = "er-visits-on-date"
  TODAY = Date.new(2026, 12, 20)
  LISTER = "DDR LISTER"
  GETS = "DDR GETS ENTRY DATA"
  LISTER_PARAMS = { "FILE" => "9009080", "FIELDS" => ".01;.02", "FLAGS" => "IP", "MAX" => "500", "XREF" => "B" }.freeze

  def visits_replay(flow) = replay(flow, CapturedReplies.flow_script(VISITS_SLUG, flow))

  def lister_raw(name) = CapturedReplies.raw(VISITS_SLUG, name)

  def refute_wire_used = assert_empty(sent)

  def test_visits_on_lists_the_visit_admitted_that_day_as_er_visit_reads_it
    visits_replay("today")

    visits = Er.visits_on(date: TODAY)

    assert_equal [ { ien: 1, dfn: 4, arrived_at: Time.new(2026, 12, 20, 13, 38, 0), pcc_visit_ien: nil,
                     visit_type: { ien: 3, name: "UNSCHEDULED" },
                     mode_of_transport: { ien: 176, name: "PRIVATE VEHICLE/WALK IN" },
                     presenting_complaint: "CHEST PAIN", esi: nil, ed_provider: nil,
                     triage_nurse: nil, triage_nurse_at: nil,
                     disposition: { ien: 164, name: "HOME" }, departed_at: Time.new(2026, 12, 20, 15, 38, 0),
                     transfer_to: nil } ], visits
    visits_replay("today") # the same captured GETS reply, read by EmergencyRoom.visit itself
    assert_equal [ Er.visit(dfn: 4, visit_ien: 1) ], visits
  end

  def test_visits_on_sends_one_lister_then_one_gets_per_row
    visits_replay("today")

    Er.visits_on(date: TODAY)

    assert_equal CapturedReplies.flow_calls(VISITS_SLUG, "today"), sent
    assert_equal [ LISTER, GETS ], sent.map(&:first)
    assert_equal LISTER_PARAMS.merge("FROM" => "3261220"), sent.first.last.first
  end

  def test_visits_on_does_not_list_the_visit_admitted_the_day_before
    visits_replay("today")

    visits = Er.visits_on(date: TODAY)

    refute(visits.any? { |v| v[:dfn] == 99_902 || v[:ien] == 2 })
  end

  def test_visits_on_carries_departed_at_for_a_departed_patient
    visits_replay("today")

    assert_equal Time.new(2026, 12, 20, 15, 38, 0), Er.visits_on(date: TODAY).first[:departed_at]
  end

  def test_visits_on_an_empty_day_is_an_empty_list_with_only_the_lister_sent
    visits_replay("empty_day")

    assert_equal [], Er.visits_on(date: Date.new(2026, 12, 17))
    assert_equal CapturedReplies.flow_calls(VISITS_SLUG, "empty_day"), sent
    assert_equal [ LISTER ], sent.map(&:first)
  end

  def test_visits_on_accepts_a_datetime_as_its_date
    visits_replay("today")

    assert_equal 1, Er.visits_on(date: DateTime.new(2026, 12, 20, 9, 30)).length
    assert_equal "3261220", sent.first.last.first["FROM"]
  end

  def test_visits_on_raises_when_the_lister_answers_with_an_error
    replay("lister_error", { LISTER => [ lister_raw("lister_error/1") ] })

    assert_raises(RpmsRpc::Client::RpcError) { Er.visits_on(date: TODAY) }
    assert_equal [ LISTER ], sent.map(&:first)
  end

  def test_visits_on_raises_when_the_lister_gives_no_reply
    replay("no_reply", { LISTER => [ "5\x00" ] })

    assert_raises(RpmsRpc::Client::RpcError) { Er.visits_on(date: TODAY) }
    assert_equal [ LISTER ], sent.map(&:first)
  end

  def test_visits_on_raises_when_the_lister_reply_has_no_data_section
    replay("no_data", { LISTER => [ "5\x00[Misc]\rMORE^3261220^0\r" ] })

    assert_raises(RpmsRpc::Client::RpcError) { Er.visits_on(date: TODAY) }
    assert_equal [ LISTER ], sent.map(&:first)
  end

  def test_visits_on_raises_when_the_page_is_full_and_still_on_the_date
    # page_ends_on_the_date/1 is a real reply: MORE marker, last row on 2026-12-19.
    replay("more", { LISTER => [ lister_raw("page_ends_on_the_date/1") ] })

    assert_raises(RpmsRpc::Client::RpcError) { Er.visits_on(date: Date.new(2026, 12, 19)) }
    assert_equal [ LISTER ], sent.map(&:first)
  end

  def test_visits_on_raises_when_a_kept_rows_admission_time_is_not_a_fileman_date
    # Derived from the real today/1 reply: only the .01 is replaced.
    bad = lister_raw("today/1").sub("3261220.1338", "NOT-A-DATE")
    refute_equal lister_raw("today/1"), bad
    replay("bad_time", { LISTER => [ bad ] })

    assert_raises(RpmsRpc::Client::RpcError) { Er.visits_on(date: TODAY) }
    assert_equal [ LISTER ], sent.map(&:first)
  end

  def test_visits_on_raises_when_a_kept_rows_patient_is_not_a_positive_integer
    # Derived from the real today/1 reply: only the .02 (DFN 4) is replaced.
    [ "X", "0", "-4" ].each do |dfn|
      bad = lister_raw("today/1").sub(/\^4\r\z/, "^#{dfn}\r")
      refute_equal lister_raw("today/1"), bad
      replay("bad_dfn", { LISTER => [ bad ] })

      assert_raises(RpmsRpc::Client::RpcError, "dfn #{dfn.inspect}") { Er.visits_on(date: TODAY) }
      assert_equal [ LISTER ], sent.map(&:first)
    end
  end

  def test_visits_on_raises_when_a_kept_row_does_not_read_back
    # not_on_file/1 is a real GETS [ERROR] reply (no such entry).
    replay("unread", { LISTER => [ lister_raw("today/1") ],
                       GETS => [ CapturedReplies.raw(SLUG, "not_on_file/1") ] })

    assert_raises(RpmsRpc::Client::RpcError) { Er.visits_on(date: TODAY) }
    assert_equal [ LISTER, GETS ], sent.map(&:first)
  end

  def test_visits_on_a_date_that_is_not_a_date_sends_nothing
    visits_replay("today")

    [ nil, "2026-12-20", 20_261_220, Time.new(2026, 12, 20, 9, 0, 0) ].each do |bad|
      assert_raises(ArgumentError, "date #{bad.inspect}") { Er.visits_on(date: bad) }
    end
    refute_wire_used
  end

  # --- midnight, string subscripts, walk end (rpms-rpc#1059, round 2) ------

  # today/1 and today/2 with the real 13:38 admission replaced by midnight,
  # which %DT stores as D.24 (the end of day D). Only the .01 value changes.
  def midnight(name) = lister_raw(name).sub("3261220.1338", "3261220.24")

  def test_visits_on_keeps_a_row_admitted_at_midnight_as_the_end_of_that_day
    replay("midnight", { LISTER => [ midnight("today/1") ], GETS => [ midnight("today/2") ] })

    visits = Er.visits_on(date: TODAY)

    assert_equal [ 1 ], visits.map { |v| v[:ien] }
    assert_equal Time.new(2026, 12, 21, 0, 0, 0), visits.first[:arrived_at]
  end

  def test_visit_reads_a_midnight_admission_as_midnight_of_the_next_day
    replay("midnight_visit", { GETS => [ midnight("today/2") ] })

    assert_equal Time.new(2026, 12, 21, 0, 0, 0), Er.visit(dfn: 4, visit_ien: 1)[:arrived_at]
  end

  def test_visits_on_does_not_list_a_midnight_row_on_the_day_before
    replay("midnight_before", { LISTER => [ midnight("today/1") ] })

    assert_equal [], Er.visits_on(date: Date.new(2026, 12, 19))
    assert_equal [ LISTER ], sent.map(&:first)
  end

  def test_visits_on_stops_at_a_row_whose_time_has_trailing_zeros
    # today/1 with a row appended: 3261220.1410 is a string subscript, sorted
    # after every number, so the walk ends there and never lists it.
    listed = lister_raw("today/1") + "7^3261220.1410^8\r"
    replay("string_subscript", { LISTER => [ listed ], GETS => [ lister_raw("today/2") ] })

    assert_equal [ 1 ], Er.visits_on(date: TODAY).map { |v| v[:ien] }
    assert_equal [ LISTER, GETS ], sent.map(&:first)
  end

  def test_visits_on_is_complete_when_a_more_page_already_went_past_the_date
    # today/1 with a MORE marker inserted and a row on the next day appended.
    listed = lister_raw("today/1").sub("[Data]", "[Misc]\rMORE^3261221.1^9\r[Data]") + "9^3261221.1^4\r"
    replay("more_past", { LISTER => [ listed ], GETS => [ lister_raw("today/2") ] })

    assert_equal [ 1 ], Er.visits_on(date: TODAY).map { |v| v[:ien] }
    assert_equal [ LISTER, GETS ], sent.map(&:first)
  end

  def test_visits_on_ends_the_walk_at_the_first_row_past_the_date
    # A later row back on the date (out of order) must not be listed.
    listed = lister_raw("today/1") + "9^3261221.1^4\r" + "10^3261220.1501^4\r"
    replay("walk_end", { LISTER => [ listed ], GETS => [ lister_raw("today/2") ] })

    assert_equal [ 1 ], Er.visits_on(date: TODAY).map { |v| v[:ien] }
    assert_equal [ LISTER, GETS ], sent.map(&:first)
  end

  def test_visits_on_a_date_without_a_seven_digit_fileman_form_sends_nothing
    visits_replay("today")

    [ Date.new(1750, 1, 1), Date.new(2700, 1, 1) ].each do |bad|
      assert_raises(ArgumentError, "date #{bad}") { Er.visits_on(date: bad) }
    end
    refute_wire_used
  end
end
