# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require_relative "property_test_helper"

# DataMapper's piece and line parsing under generated rows (rpms-rpc#478).
# Arbitrary pieces parse without raising, in every coercion type; a data row
# of string fields joins back to the line it was read from; and a row read
# from an altered line says altered: true, while its clean neighbours do not.
class RpmsRpc::DataMapperPropertyTest < Minitest::Test
  include PropertyTestHelper

  Mapping = RpmsRpc::DataMapper::Mapping
  WIDTH = 8
  TYPES = %i[string integer float fileman_date fileman_datetime external_date external_datetime slash_date boolean].freeze

  STRINGS = Mapping.new(:property_strings).tap { |m| WIDTH.times { |i| m.field i, :"p#{i}" } }
  TYPED = Mapping.new(:property_typed).tap { |m| TYPES.each_with_index { |type, i| m.field i, :"f#{i}", type } }

  # Values a piece holds in replies: FileMan and external dates, numbers,
  # signed codes, and the near misses of each.
  SHAPED = %w[3250115 3250115.0915 3250231 3251301.2561 2800101.1 SEP\ 04,\ 2026 FEB\ 30,\ 2026@25:00
              01/02/2026 02/30/2026 -1 1 0 1.5 .5 1e5 0x1A 1_000 Infinity NaN YES yes].map(&:b).freeze

  def piece(random)
    case random.rand(4)
    when 0 then "".b
    when 1 then SHAPED.sample(random: random)
    else bytes(random, PLAIN + MULTIBYTE + CONTROLS, max: 6)
    end
  end

  # A line of 1 to WIDTH pieces, so "^" may lead, trail or repeat.
  def line(random) = Array.new(random.rand(1..WIDTH)) { piece(random) }.join(CARET)

  def text(raw) = RpmsRpc::Reply.text(raw).to_s

  def test_arbitrary_pieces_and_lines_parse_without_raising_in_every_type
    rows = ->(random) { Array.new(random.rand(0..5)) { random.rand(5).zero? ? bytes(random) : line(random) } + [ "" ] * random.rand(0..2) }
    for_all(rows) do |raw|
      [ STRINGS, TYPED ].each do |mapping|
        reply = RpmsRpc::Reply.from_wire(raw, controls: true)
        mapping.parse_many(reply)
        mapping.parse_many(raw.map { |item| text(item) })
        mapping.parse_many(RpmsRpc::Reply.text(raw.join("\r\n")))
        mapping.parse_one(reply)
        raw.each { |item| mapping.parse_one(text(item)) }
      end
    end
  end

  def data_row?(line) = !line.empty? && !RpmsRpc::DataMapper.non_data_row?(line) && !RpmsRpc::DataMapper.recordset_header_row?(line)

  def test_a_data_row_of_string_pieces_joins_back_to_its_line
    for_all(->(random) { Array.new(random.rand(1..5)) { text(line(random)) } }) do |lines|
      data = lines.select { |l| data_row?(l) }
      rows = STRINGS.parse_many(lines)

      assert_equal data.size, rows.size
      data.zip(rows).each do |source, row|
        joined = row.values_at(*STRINGS.fields.map(&:attribute)).first(source.count("^") + 1).map(&:to_s).join("^")
        assert_equal source, joined
        assert_equal row, STRINGS.parse_one(source)
      end
    end
  end

  # Rows that each name their own line ("R0", "R1" ...) in piece 0, with any
  # bytes after it, so a row's flag can be checked against its own line.
  def numbered(random)
    { rows: Array.new(random.rand(1..6)) { |i| "R#{i}^".b + bytes(random, ANY - BREAKS) }, controls: random.rand(2).zero? }
  end

  def test_a_row_read_from_an_altered_line_says_altered_and_a_clean_row_does_not
    for_all(method(:numbered)) do |input|
      raw, controls = input.values_at(:rows, :controls)
      reply = RpmsRpc::Reply.from_wire(raw, controls: controls)
      altered = raw.map { |row| !valid_utf8?(row) || (controls && control?(row)) }

      rows = STRINGS.parse_many(reply)
      assert_equal raw.size, rows.size
      rows.each { |row| assert_equal altered[row[:p0].delete_prefix("R").to_i] || nil, row[:altered] }
      assert_equal altered.any? || nil, STRINGS.parse_one(reply)[:altered]
    end
  end

  def test_a_row_read_from_an_altered_line_of_a_blob_says_altered
    for_all(method(:numbered)) do |input|
      raw = input[:rows]
      rows = STRINGS.parse_many(RpmsRpc::Reply.text(raw.join("\n")))

      rows.each do |row|
        source = raw[row[:p0].delete_prefix("R").to_i]
        assert row[:altered], "row #{row[:p0]} came from a line with a replaced byte" unless valid_utf8?(source)
      end
      rows.each { |row| refute row.key?(:altered) } if raw.all? { |row| valid_utf8?(row) }
    end
  end
end
