# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/cia_client"
require_relative "property_test_helper"

# The CIA reply reader under generated replies (rpms-rpc#478). CiaClient#call_rpc
# reads a raw {CIA} reply (sequence echo, ack flag, body) into lines. Here each
# raw reply is handed to the client's own call_rpc in place of the wire
# exchange, so the parse is the real one. The DEL byte is the frame's end and
# never reaches the reader, so no body holds it.
class RpmsRpc::CiaReplyPropertyTest < Minitest::Test
  include PropertyTestHelper

  BODY = (ANY - [ "\x01".b, "\x7f".b ]).freeze
  CLEAN = (PLAIN + MULTIBYTE + [ CARET ]).freeze
  # Dirt that stays inside a line: a byte that is not UTF-8, or a control
  # character the reader maps to a space. ($C(1) starts an error, and $C(30)
  # and $C(31) are framing.)
  DIRT = (INVALID + CONTROLS - [ "\x01".b, "\x7f".b ]).freeze

  def read(body)
    client = RpmsRpc::CiaClient.new
    raw = "1\x00".b + body
    client.define_singleton_method(:call_rpc_raw) { |*| raw }
    client.call_rpc("PROPERTY TEST")
  end

  def test_any_data_body_reads_as_valid_lines_with_no_control_characters
    for_all(->(random) { bytes(random, BODY, max: 40) }) do |body|
      reply = read(body)

      assert_kind_of RpmsRpc::Reply, reply
      reply.each { |line| assert line.valid_encoding? && !line.match?(/[\x00-\x1f\x7f]/) }
      assert reply.altered?, "a byte that is not UTF-8 was replaced" unless valid_utf8?(body)
      assert reply.altered?, "a control character was mapped" if control?(body.delete("\r\n\x1e\x1f"))
    end
  end

  def test_an_error_flag_anywhere_in_a_body_raises_a_typed_rpc_error_with_printable_text
    for_all(->(random) { bytes(random, BODY, max: 20) + "\x01".b + bytes(random, BODY, max: 20) }) do |body|
      error = assert_raises(RpmsRpc::Client::RpcError) { read(body) }
      assert_match(/\A[\x20-\x7e]*\z/, error.message)
    end
  end

  # Clean lines, joined by one kind of row break, with or without the one
  # final break (for $C(30) rows, also the $C(31) end node). The last line is
  # not empty: a trailing empty line is not a clean shape.
  def clean_reply(random)
    lines = Array.new(random.rand(1..6)) { bytes(random, CLEAN, max: 8) }
    lines[-1] = bytes(random, CLEAN, max: 7) + "A".b
    separator = [ "\r\n", "\r", "\n", "\x1e" ].sample(random: random).b
    ending = [ "".b, separator, (separator == "\x1e" ? "\x1e\x1f".b : separator) ].sample(random: random)
    { lines: lines, separator: separator, ending: ending, body: lines.join(separator) + ending }
  end

  def test_a_clean_reply_reads_back_line_for_line_and_is_not_altered
    for_all(method(:clean_reply)) do |input|
      reply = read(input[:body])

      assert_equal input[:lines].map { |line| line.dup.force_encoding(Encoding::UTF_8) }, reply
      refute reply.altered?
    end
  end

  def test_dirt_in_one_line_of_a_clean_reply_flags_that_line
    dirty = lambda do |random|
      input = clean_reply(random)
      at = input[:lines].each_index.select { |i| !input[:lines][i].empty? }.sample(random: random)
      line = input[:lines][at]
      cut = random.rand(0..line.bytesize)
      input[:lines][at] = line.byteslice(0, cut) + DIRT.sample(random: random) + line.byteslice(cut..)
      input.merge(at: at, body: input[:lines].join(input[:separator]) + input[:ending])
    end
    for_all(dirty) do |input|
      reply = read(input[:body])

      assert reply.altered?
      assert_includes reply.altered_lines, input[:at]
    end
  end
end
