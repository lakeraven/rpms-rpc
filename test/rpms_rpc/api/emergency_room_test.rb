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
  # The visits admitted on a date: two DDR LISTER calls over the B index of
  # #9009080, because on a date-type index the PART walk stops at the first
  # value that does not start with PART. First the numbers (PART = the FileMan
  # date), then the strings (a non-canonical FROM, "<day>.", starts the walk in
  # the string region, so a .01 filed with trailing zeros is listed). Rows are
  # merged, deduplicated by ien, sorted by numeric .01 then ien, and each is
  # read back with EmergencyRoom.visit. Replays
  # test/fixtures/captured_replies/er-visits-on-date.yml.

  VISITS_SLUG = "er-visits-on-date"
  TODAY = Date.new(2026, 12, 20)
  LISTER = "DDR LISTER"
  GETS = "DDR GETS ENTRY DATA"
  NUMBERS_PARAMS = { "FILE" => "9009080", "FIELDS" => ".01;.02", "FLAGS" => "IP", "MAX" => "500",
                     "PART" => "3261220", "XREF" => "B" }.freeze
  STRINGS_PARAMS = { "FILE" => "9009080", "FIELDS" => ".01;.02", "FLAGS" => "IP", "MAX" => "500",
                     "FROM" => "3261220.", "PART" => "3261220.", "XREF" => "B" }.freeze

  def visits_replay(flow) = replay(flow, CapturedReplies.flow_script(VISITS_SLUG, flow))

  def lister_raw(name) = CapturedReplies.raw(VISITS_SLUG, name)

  def refute_wire_used = assert_empty(sent)

  def lister_replies(first, second = lister_raw("empty_day/2")) = { LISTER => [ first, second ] }

  # EmergencyRoom.visit itself, replayed from one GETS capture.
  def visit_read(gets_raw, dfn, ien)
    replay("visit_#{ien}", { GETS => [ gets_raw ] })
    Er.visit(dfn: dfn, visit_ien: ien)
  end

  def test_visits_on_lists_the_visits_admitted_that_day_in_admission_order_as_er_visit_reads_them
    expected = [ visit_read(lister_raw("today/3"), 990_015, 3), visit_read(lister_raw("today/4"), 4, 1) ]
    visits_replay("today")

    visits = Er.visits_on(date: TODAY)

    assert_equal [ 3, 1 ], visits.map { |v| v[:ien] }
    assert_equal [ 990_015, 4 ], visits.map { |v| v[:dfn] }
    assert_equal [ Time.new(2026, 12, 20, 1, 10, 0), Time.new(2026, 12, 20, 14, 41, 0) ], visits.map { |v| v[:arrived_at] }
    assert_equal expected, visits
    assert_equal "CHEST PAIN", visits.last[:presenting_complaint]
    assert_equal({ ien: 176, name: "PRIVATE VEHICLE/WALK IN" }, visits.last[:mode_of_transport])
  end

  def test_visits_on_sends_the_numbers_lister_then_the_strings_lister_then_one_gets_per_row
    visits_replay("today")

    Er.visits_on(date: TODAY)

    assert_equal CapturedReplies.flow_calls(VISITS_SLUG, "today"), sent
    assert_equal [ LISTER, LISTER, GETS, GETS ], sent.map(&:first)
    assert_equal NUMBERS_PARAMS, sent[0].last.first
    assert_equal STRINGS_PARAMS, sent[1].last.first
    refute_includes sent[0].last.first.keys, "FROM"
  end

  def test_visits_on_reads_yesterdays_visits_and_orders_a_tie_in_admission_time_by_ien
    visits_replay("yesterday")

    visits = Er.visits_on(date: TODAY - 1)

    assert_equal [ 2, 4 ], visits.map { |v| v[:ien] }
    assert_equal [ 99_902, 990_017 ], visits.map { |v| v[:dfn] }
    assert_equal [ Time.new(2026, 12, 19, 14, 10, 0) ] * 2, visits.map { |v| v[:arrived_at] }
    assert_equal CapturedReplies.flow_calls(VISITS_SLUG, "yesterday"), sent
  end

  def test_visits_on_does_not_list_the_visit_admitted_the_day_before
    visits_replay("today")

    visits = Er.visits_on(date: TODAY)

    refute(visits.any? { |v| v[:dfn] == 99_902 || v[:ien] == 2 })
  end

  def test_visits_on_carries_departed_at_for_a_departed_patient
    visits_replay("today")

    visits = Er.visits_on(date: TODAY)

    assert_equal Time.new(2026, 12, 20, 16, 41, 0), visits.find { |v| v[:ien] == 1 }[:departed_at]
    assert_nil visits.find { |v| v[:ien] == 3 }[:departed_at]
  end

  def test_visits_on_an_empty_day_is_an_empty_list_with_only_the_two_listers_sent
    visits_replay("empty_day")

    assert_equal [], Er.visits_on(date: Date.new(2026, 12, 17))
    assert_equal CapturedReplies.flow_calls(VISITS_SLUG, "empty_day"), sent
    assert_equal [ LISTER, LISTER ], sent.map(&:first)
  end

  def test_visits_on_accepts_a_datetime_as_its_date
    visits_replay("today")

    assert_equal 2, Er.visits_on(date: DateTime.new(2026, 12, 20, 9, 30)).length
    assert_equal "3261220", sent[0].last.first["PART"]
    assert_equal "3261220.", sent[1].last.first["PART"]
  end

  def test_visits_on_lists_a_string_row_that_both_walks_returned_once
    # The first walk can include strings when nothing sorts between: derive that
    # reply from today/1 with today/2's row appended.
    both = lister_raw("today/1") + "3^3261220.0110^990015\r"
    replay("dup", { LISTER => [ both, lister_raw("today/2") ],
                    GETS => [ lister_raw("today/3"), lister_raw("today/4") ] })

    visits = Er.visits_on(date: TODAY)

    assert_equal [ 3, 1 ], visits.map { |v| v[:ien] }
    assert_equal [ LISTER, LISTER, GETS, GETS ], sent.map(&:first)
  end

  # --- a failing reply on either lister call ---------------------------------

  FAILING_REPLIES = {
    "an [Errors] reply" => -> { lister_raw("lister_error/1") },
    "no reply" => -> { "5\x00" },
    "no data section" => -> { "5\x00[Misc]\rSOMETHING^3261220^0\r" },
    "a MORE marker (a real reply)" => -> { lister_raw("page_ends_on_the_date/1") },
    "a MORE marker and no rows" => -> { "5\x00[Misc]\rMORE^3261220.5^9\r[Data]\r" }
  }.freeze

  def test_visits_on_raises_when_the_first_lister_fails_and_never_sends_the_second
    FAILING_REPLIES.each do |label, reply|
      replay("first_fails", lister_replies(instance_exec(&reply), lister_raw("today/2")))

      assert_raises(RpmsRpc::Client::RpcError, label) { Er.visits_on(date: TODAY) }
      assert_equal [ LISTER ], sent.map(&:first), label
    end
  end

  def test_visits_on_raises_when_the_second_lister_fails
    FAILING_REPLIES.each do |label, reply|
      replay("second_fails", lister_replies(lister_raw("today/1"), instance_exec(&reply)))

      assert_raises(RpmsRpc::Client::RpcError, label) { Er.visits_on(date: TODAY) }
      assert_equal [ LISTER, LISTER ], sent.map(&:first), label
    end
  end

  # --- a row that cannot be trusted raises, on either reply -------------------

  def test_visits_on_raises_when_a_rows_admission_time_is_not_a_fileman_date
    # Derived from the real today/1 and today/2 replies: only one .01 is replaced.
    [ "NOT-A-DATE", "3261220.2561", "326122.1", "3261220.", "3261220.14.16" ].each do |value|
      bad = lister_raw("today/1").sub("3261220.1441", value)
      refute_equal lister_raw("today/1"), bad
      replay("bad_time", lister_replies(bad))
      assert_raises(RpmsRpc::Client::RpcError, "numbers time #{value.inspect}") { Er.visits_on(date: TODAY) }
      refute_includes sent.map(&:first), GETS

      bad = lister_raw("today/2").sub("3261220.0110", value)
      refute_equal lister_raw("today/2"), bad
      replay("bad_time", lister_replies(lister_raw("empty_day/1"), bad))
      assert_raises(RpmsRpc::Client::RpcError, "strings time #{value.inspect}") { Er.visits_on(date: TODAY) }
      refute_includes sent.map(&:first), GETS
    end
  end

  def test_visits_on_raises_when_a_row_is_off_the_day_it_was_listed_for
    # A row on the next day breaks the PART contract.
    off = lister_raw("today/1") + "9^3261221.1^4\r"
    replay("off_day", lister_replies(off))

    assert_raises(RpmsRpc::Client::RpcError) { Er.visits_on(date: TODAY) }
    refute_includes sent.map(&:first), GETS

    off = lister_raw("today/2") + "9^3261221.1^4\r"
    replay("off_day_strings", lister_replies(lister_raw("empty_day/1"), off))

    assert_raises(RpmsRpc::Client::RpcError) { Er.visits_on(date: TODAY) }
    refute_includes sent.map(&:first), GETS
  end

  def test_visits_on_raises_when_a_rows_patient_is_not_a_positive_integer
    # Derived from the real replies: only one .02 is replaced.
    [ "X", "0", "-4" ].each do |dfn|
      bad = lister_raw("today/1").sub(/\^4\r\z/, "^#{dfn}\r")
      refute_equal lister_raw("today/1"), bad
      replay("bad_dfn", lister_replies(bad))
      assert_raises(RpmsRpc::Client::RpcError, "dfn #{dfn.inspect}") { Er.visits_on(date: TODAY) }
      refute_includes sent.map(&:first), GETS

      bad = lister_raw("today/2").sub(/\^990015\r\z/, "^#{dfn}\r")
      refute_equal lister_raw("today/2"), bad
      replay("bad_dfn", lister_replies(lister_raw("empty_day/1"), bad))
      assert_raises(RpmsRpc::Client::RpcError, "strings dfn #{dfn.inspect}") { Er.visits_on(date: TODAY) }
      refute_includes sent.map(&:first), GETS
    end
  end

  def test_visits_on_raises_when_a_rows_ien_is_not_a_positive_integer
    [ "X", "0", "-3" ].each do |ien|
      bad = lister_raw("today/1").sub("\r1^3261220.1441", "\r#{ien}^3261220.1441")
      refute_equal lister_raw("today/1"), bad
      replay("bad_ien", lister_replies(bad))
      assert_raises(RpmsRpc::Client::RpcError, "ien #{ien.inspect}") { Er.visits_on(date: TODAY) }
      refute_includes sent.map(&:first), GETS

      bad = lister_raw("today/2").sub("\r3^3261220.0110", "\r#{ien}^3261220.0110")
      refute_equal lister_raw("today/2"), bad
      replay("bad_ien", lister_replies(lister_raw("empty_day/1"), bad))
      assert_raises(RpmsRpc::Client::RpcError, "strings ien #{ien.inspect}") { Er.visits_on(date: TODAY) }
      refute_includes sent.map(&:first), GETS
    end
  end

  def test_visits_on_raises_when_a_listed_row_does_not_read_back
    # not_on_file/1 is a real GETS [ERROR] reply (no such entry).
    replay("unread", { LISTER => [ lister_raw("today/1"), lister_raw("today/2") ],
                       GETS => [ CapturedReplies.raw(SLUG, "not_on_file/1") ] })

    assert_raises(RpmsRpc::Client::RpcError) { Er.visits_on(date: TODAY) }
    assert_equal [ LISTER, LISTER, GETS ], sent.map(&:first)
  end

  def test_visits_on_a_date_that_is_not_a_date_sends_nothing
    visits_replay("today")

    [ nil, "2026-12-20", 20_261_220, Time.new(2026, 12, 20, 9, 0, 0) ].each do |bad|
      assert_raises(ArgumentError, "date #{bad.inspect}") { Er.visits_on(date: bad) }
    end
    refute_wire_used
  end

  def test_visits_on_a_date_without_a_seven_digit_fileman_form_sends_nothing
    visits_replay("today")

    [ Date.new(1750, 1, 1), Date.new(2700, 1, 1) ].each do |bad|
      assert_raises(ArgumentError, "date #{bad}") { Er.visits_on(date: bad) }
    end
    refute_wire_used
  end

  # --- midnight, string subscripts, date-only (rpms-rpc#1059) -----------------

  # A lister or GETS capture with DFN 4's real 14:41 admission replaced by
  # +value+; only that .01 changes.
  def with_admission(name, value) = lister_raw(name).sub("3261220.1441", value)

  def test_visits_on_keeps_a_row_admitted_at_midnight_listed_under_that_day_and_sorts_it_last
    replay("midnight", { LISTER => [ with_admission("today/1", "3261220.24"), lister_raw("today/2") ],
                         GETS => [ lister_raw("today/3"), with_admission("today/4", "3261220.24") ] })

    visits = Er.visits_on(date: TODAY)

    assert_equal [ 3, 1 ], visits.map { |v| v[:ien] }
    assert_equal Time.new(2026, 12, 21, 0, 0, 0), visits.last[:arrived_at]
    assert_equal [ LISTER, LISTER, GETS, GETS ], sent.map(&:first)
  end

  def test_visit_reads_a_midnight_admission_as_midnight_of_the_next_day
    replay("midnight_visit", { GETS => [ with_admission("today/4", "3261220.24") ] })

    assert_equal Time.new(2026, 12, 21, 0, 0, 0), Er.visit(dfn: 4, visit_ien: 1)[:arrived_at]
  end

  def test_visits_on_keeps_a_row_filed_with_a_date_only_admission_time_and_sorts_it_first
    replay("date_only", { LISTER => [ with_admission("today/1", "3261220"), lister_raw("today/2") ],
                          GETS => [ with_admission("today/4", "3261220"), lister_raw("today/3") ] })

    visits = Er.visits_on(date: TODAY)

    assert_equal [ 1, 3 ], visits.map { |v| v[:ien] }
    assert_equal [ LISTER, LISTER, GETS, GETS ], sent.map(&:first)
  end

  def test_visits_on_keeps_a_string_subscript_row_and_orders_it_by_numeric_value_not_index_order
    visits_replay("today") # numbers walk: IEN 1 (.1441); strings walk: IEN 3 ("3261220.0110")

    visits = Er.visits_on(date: TODAY)

    assert_equal [ 3, 1 ], visits.map { |v| v[:ien] }
    assert_includes lister_raw("today/1"), "3261220.1441"
    assert_includes lister_raw("today/2"), "3261220.0110"
  end
end
