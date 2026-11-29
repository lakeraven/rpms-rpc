# frozen_string_literal: true

require "minitest/autorun"
require "date"
require "rpms_rpc/fileman_date_parser"

class RpmsRpc::FilemanDateParserTest < Minitest::Test
  P = RpmsRpc::FilemanDateParser

  # -- parse_date -------------------------------------------------------------

  def test_parse_date_basic
    assert_equal Date.new(1980, 1, 1), P.parse_date("2800101")
  end

  def test_parse_date_2025
    assert_equal Date.new(2025, 1, 1), P.parse_date("3250101")
  end

  def test_parse_date_strips_time_part
    assert_equal Date.new(2025, 1, 1), P.parse_date("3250101.0915")
  end

  def test_parse_date_returns_nil_for_nil
    assert_nil P.parse_date(nil)
  end

  def test_parse_date_returns_nil_for_empty
    assert_nil P.parse_date("")
  end

  def test_parse_date_returns_nil_for_invalid_month
    assert_nil P.parse_date("3251301") # month 13
  end

  def test_parse_date_returns_nil_for_invalid_day
    assert_nil P.parse_date("3250230") # Feb 30
  end

  def test_parse_date_returns_nil_for_wrong_length
    assert_nil P.parse_date("325101") # 6 digits
  end

  # A piece of only dots has no date part at all. It reads as nil like any
  # other value that is not a date; it raised NoMethodError, and a date field
  # holding it failed the whole DataMapper read. Found by
  # the property test that fed DataMapper generated pieces.
  def test_parse_date_returns_nil_for_a_value_of_only_dots
    [ ".", "..", "..." ].each do |value|
      assert_nil P.parse_date(value)
      assert_nil P.parse_datetime_or_date(value)
    end
  end

  # -- parse_datetime ---------------------------------------------------------

  def test_parse_datetime_with_hhmm
    result = P.parse_datetime("3250101.0915")
    assert_equal 2025, result.year
    assert_equal 1, result.month
    assert_equal 1, result.day
    assert_equal 9, result.hour
    assert_equal 15, result.min
  end

  def test_parse_datetime_with_hh_only
    result = P.parse_datetime("3250101.09")
    assert_equal 9, result.hour
    assert_equal 0, result.min
  end

  def test_parse_datetime_returns_nil_without_time_part
    assert_nil P.parse_datetime("3250101")
  end

  def test_parse_datetime_returns_nil_for_invalid_hour
    assert_nil P.parse_datetime("3250101.2500")
  end

  def test_parse_datetime_with_seconds
    result = P.parse_datetime("3250101.091533")
    assert_equal 2025, result.year
    assert_equal 9, result.hour
    assert_equal 15, result.min
    assert_equal 33, result.sec
  end

  def test_parse_datetime_returns_nil_for_invalid_seconds
    assert_nil P.parse_datetime("3250101.091560")
  end

  def test_parse_datetime_odd_length_is_a_truncated_trailing_zero
    # FileMan's unary + drops trailing zeros: ".09153" is 09:15:30.
    assert_equal Time.new(2025, 1, 1, 9, 15, 30), P.parse_datetime("3250101.09153")
  end

  def test_parse_datetime_returns_nil_for_unsupported_length
    assert_nil P.parse_datetime("3250101.0915334")
  end

  # -- format_datetime with seconds ------------------------------------------

  def test_format_datetime_with_seconds_true_emits_six_digit_time
    t = Time.new(2025, 1, 1, 9, 15, 33)
    assert_equal "3250101.091533", P.format_datetime(t, seconds: true)
  end

  def test_format_datetime_seconds_round_trips_through_parse
    t = Time.new(2025, 6, 15, 14, 30, 42)
    formatted = P.format_datetime(t, seconds: true)
    parsed = P.parse_datetime(formatted)
    assert_equal t.sec, parsed.sec, "seconds should survive round-trip"
  end

  # -- format_date ------------------------------------------------------------

  def test_format_date_basic
    assert_equal "3250101", P.format_date(Date.new(2025, 1, 1))
  end

  def test_format_date_pads_month_and_day
    assert_equal "3250105", P.format_date(Date.new(2025, 1, 5))
  end

  def test_format_date_returns_nil_for_nil
    assert_nil P.format_date(nil)
  end

  # -- format_datetime --------------------------------------------------------

  def test_format_datetime_basic
    t = Time.new(2025, 1, 1, 9, 15, 0)
    assert_equal "3250101.0915", P.format_datetime(t)
  end

  def test_round_trip
    t = Time.new(2025, 6, 15, 14, 30, 0)
    formatted = P.format_datetime(t)
    parsed = P.parse_datetime(formatted)
    assert_equal t.year, parsed.year
    assert_equal t.month, parsed.month
    assert_equal t.day, parsed.day
    assert_equal t.hour, parsed.hour
    assert_equal t.min, parsed.min
  end

  # FileMan values produced with unary + drop trailing zeros (e.g.
  # +VAIP(17,1) in DISCHRG^ORWPT): ".1" is 10:00, ".093" is 09:30.
  def test_parse_datetime_pads_odd_length_time_parts
    assert_equal Time.new(2025, 1, 1, 10, 0, 0), P.parse_datetime("3250101.1")
    assert_equal Time.new(2025, 1, 1, 9, 30, 0), P.parse_datetime("3250101.093")
  end

  # -- external format (DD^%DT output) ----------------------------------------
  #
  # DD^%DT emits "SEP 04, 2026" (3-letter month, comma-space, 4-digit year)
  # with an optional "@HH:MM[:SS]" time; BSDX05 translates the "@" to a space
  # before writing rows (BSDX05.m:100-101).

  def test_parse_external_date
    assert_equal Date.new(2026, 9, 4), P.parse_external_date("SEP 04, 2026")
  end

  def test_parse_external_date_tolerates_missing_space_after_comma
    assert_equal Date.new(2026, 9, 4), P.parse_external_date("SEP 04,2026")
  end

  def test_parse_external_date_ignores_time_portion
    assert_equal Date.new(2026, 9, 4), P.parse_external_date("SEP 04, 2026@09:00")
  end

  def test_parse_external_date_rejects_garbage
    assert_nil P.parse_external_date("NOTAMONTH 04, 2026")
    assert_nil P.parse_external_date("3260904")
    assert_nil P.parse_external_date("")
    assert_nil P.parse_external_date(nil)
  end

  def test_parse_external_datetime_space_separated
    assert_equal Time.new(2026, 9, 4, 9, 0, 0),
                 P.parse_external_datetime("SEP 04, 2026 09:00")
  end

  def test_parse_external_datetime_at_sign_and_seconds
    assert_equal Time.new(2026, 9, 4, 14, 30, 22),
                 P.parse_external_datetime("SEP 04, 2026@14:30:22")
  end

  def test_parse_external_datetime_without_time_is_midnight
    assert_equal Time.new(2026, 9, 4, 0, 0, 0),
                 P.parse_external_datetime("SEP 04, 2026")
  end

  def test_parse_external_datetime_rejects_garbage
    assert_nil P.parse_external_datetime("3260904.0900")
    assert_nil P.parse_external_datetime("")
    assert_nil P.parse_external_datetime(nil)
  end

  def test_format_external_round_trip
    assert_equal "SEP 04, 2026", P.format_external_date(Date.new(2026, 9, 4))
    assert_equal "SEP 04, 2026 09:00",
                 P.format_external_datetime(Time.new(2026, 9, 4, 9, 0, 0))
    assert_equal Date.new(2026, 9, 4),
                 P.parse_external_date(P.format_external_date(Date.new(2026, 9, 4)))
  end

  # -- parse_datetime_or_date ------------------------------------------------

  def test_parse_datetime_or_date_reads_a_value_carrying_a_time
    assert_equal Time.new(2026, 6, 7, 14, 30, 0),
                 P.parse_datetime_or_date("3260607.1430")
  end

  def test_parse_datetime_or_date_reads_a_date_only_value_as_midnight
    assert_equal Time.new(2026, 6, 7, 0, 0, 0), P.parse_datetime_or_date("3260607")
  end

  # A value that CARRIES a time fraction but whose time is illegal must not
  # silently degrade to midnight: Measurement#resolve_date labels whatever
  # comes back as the :event (clinical) time and stops looking, so a bogus
  # midnight would be published as the moment of care.
  def test_parse_datetime_or_date_rejects_an_illegal_time_rather_than_using_midnight
    assert_nil P.parse_datetime_or_date("3260607.9"),   "hour 90 is not a time"
    assert_nil P.parse_datetime_or_date("3260607.25"),  "hour 25 is not a time"
    assert_nil P.parse_datetime_or_date("3260607.1465"), "minute 65 is not a time"
  end

  def test_parse_datetime_or_date_rejects_unparseable_values
    assert_nil P.parse_datetime_or_date(nil)
    assert_nil P.parse_datetime_or_date("")
    assert_nil P.parse_datetime_or_date("garbage")
  end
end
