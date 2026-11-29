# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/bmx_client"
require "rpms_rpc/xwb_client"
require_relative "property_test_helper"

# Frame limits under generated values (rpms-rpc#480). A request either frames
# and reads back byte for byte, or raises the typed Client::FrameTooLongError
# with nothing written and the connection kept. It is never cut short.
# XwbClient#lpack frames each value with three length digits, so 999 bytes;
# BmxClient refuses a request over BMXMBRK's 512-byte cut. Values sit at the
# limit, one under and one over, in any bytes, tagged binary or UTF-8.
class RpmsRpc::FrameLimitsPropertyTest < Minitest::Test
  include PropertyTestHelper

  XWB_LIMIT = 999
  BMX_LIMIT = 512

  # A socket that only records what is written. A refused request never
  # reaches a read, so nothing is ever read from it.
  class WriteLog
    attr_reader :writes

    def initialize = @writes = []
    def write(bytes) = (@writes << bytes.b) && bytes.bytesize
    def flush; end
    def close; end
    def closed? = false
  end

  def connected(client_class)
    client = client_class.new
    client.instance_variable_set(:@socket, WriteLog.new)
    client.instance_variable_set(:@connected, true)
    client
  end

  def rpc_name(random) = Array.new(random.rand(1..30)) { [ *("A".."Z"), " " ].sample(random: random) }.join

  # A value of exactly +size+ bytes from every kind of token.
  def value_of(random, size)
    raw = +"".b
    raw << ANY.sample(random: random) while raw.bytesize < size
    raw = raw.byteslice(0, size)
    random.rand(2).zero? ? raw : raw.force_encoding(Encoding::UTF_8)
  end

  def assert_refused(client, name, params)
    assert_raises(RpmsRpc::Client::FrameTooLongError) { client.call_rpc(name, *params) }
    assert_empty client.instance_variable_get(:@socket).writes, "a refused request writes nothing"
    assert client.connected?, "a refused request leaves the connection as it was"
  end

  # -- XWB ---------------------------------------------------------------------

  # One to four params, each a literal or a list of up to three values. One
  # value is 998, 999 or 1000 bytes; the others are anywhere from 0 to 1000.
  def xwb_request(random)
    sizes = Array.new(random.rand(1..5)) { random.rand(0..XWB_LIMIT + 1) }
    sizes[random.rand(sizes.size)] = XWB_LIMIT + random.rand(-1..1)
    values = sizes.map { |size| value_of(random, size) }
    params = []
    params << (random.rand(3).zero? ? values.shift(random.rand(1..3)) : values.shift) until values.empty?
    { name: rpc_name(random), params: params }
  end

  # The frame read back as XWBPRS reads it: the name by its length byte, then
  # each value by its three length digits. Returns [name, params].
  def read_xwb(frame)
    at = 0
    take = ->(count) { frame.byteslice(at, count).tap { at += count } }
    lpacked = -> { take.(Integer(take.(3), 10)) }
    assert_equal "[XWB]11302\x011".b, take.(12)
    name = take.(take.(1).ord)
    assert_equal "5", take.(1)
    params = []
    if frame.byteslice(at, 2) == "4f"
      take.(2)
    else
      until frame.byteslice(at, 1) == RpmsRpc::Client::EOT
        case take.(1)
        when "0" then params << lpacked.()
        when "2"
          list = []
          loop do
            lpacked.() # the key, "1", "2" ...
            list << lpacked.()
            separator = take.(1)
            break if separator == "f"

            assert_equal "t", separator
          end
          next params << list
        else flunk "not a param type at byte #{at - 1}"
        end
        assert_equal "f", take.(1)
      end
    end
    assert_equal RpmsRpc::Client::EOT, take.(1)
    assert_equal frame.bytesize, at, "nothing after the EOT"
    [ name, params ]
  end

  def test_an_xwb_value_frames_whole_up_to_999_bytes_and_one_more_is_refused_unsent
    for_all(method(:xwb_request)) do |request|
      name, params = request.values_at(:name, :params)
      client = connected(RpmsRpc::XwbClient)
      if params.flatten.any? { |value| value.bytesize > XWB_LIMIT }
        assert_refused(client, name, params)
      else
        frame = client.build_rpc_message(name, params.map { |param| client.encode_param(param) })
        expected = params.map { |param| param.is_a?(Array) ? param.map(&:b) : param.b }
        assert_equal [ name.b, expected ], read_xwb(frame)
      end
    end
  end

  def test_lpack_is_the_three_digit_byte_count_then_the_value_or_a_typed_refusal
    for_all(->(random) { value_of(random, XWB_LIMIT + random.rand(-3..3)) }) do |value|
      if value.bytesize > XWB_LIMIT
        assert_raises(RpmsRpc::Client::FrameTooLongError) { RpmsRpc::XwbClient.new.lpack(value) }
      else
        assert_equal format("%03d", value.bytesize).b + value.b, RpmsRpc::XwbClient.new.lpack(value)
      end
    end
  end

  # -- BMX ---------------------------------------------------------------------

  # Bytes build_bmx_message adds around the name and values: the header
  # "015RPMS_RPC;0;0;0;" (18) and the 5-digit length and flag (6), then with
  # params a "^", the 5-digit block length, and 4 bytes ahead of each value.
  def bmx_size(name, values) = 24 + name.bytesize + (values.empty? ? 0 : 6 + values.sum { |value| 4 + value.bytesize })

  # A request whose whole size is 511, 512 or 513 bytes, or (one case in
  # four) one to four values of any size up to 600 bytes.
  def bmx_request(random)
    name = rpc_name(random)
    values = Array.new(random.rand(1..4)) { value_of(random, random.rand(0..(random.rand(4).zero? ? 600 : 60))) }
    unless random.rand(4).zero?
      last = BMX_LIMIT + random.rand(-1..1) - bmx_size(name, values[0...-1]) - (values.size == 1 ? 10 : 4)
      values[-1] = value_of(random, [ last, 0 ].max)
    end
    { name: name, params: values }
  end

  # The request read back as BMXMBRK reads it: PRSP's 3-digit header length,
  # PRSM's 5-digit length and flag, PRSA's first "^", then PRSB's 5-digit
  # block length and, per value, its length plus one, its type and itself.
  def read_bmx(body)
    header = body.byteslice(3, Integer(body.byteslice(0, 3), 10))
    assert_equal "RPMS_RPC;0;0;0;", header
    message = body.byteslice((3 + header.bytesize)..)
    assert_equal message.bytesize, Integer(message.byteslice(0, 5), 10), "PRSM's length counts the whole message"
    assert_equal "0", message.byteslice(5, 1)
    name, block = message.byteslice(6..).split("^", 2)
    return [ name, [] ] if block.nil?

    inner = block.byteslice(5..)
    assert_equal inner.bytesize, Integer(block.byteslice(0, 5), 10)
    values = []
    until inner.empty?
      size = Integer(inner.byteslice(0, 3), 10) - 1
      assert_equal "0", inner.byteslice(3, 1)
      values << inner.byteslice(4, size)
      inner = inner.byteslice((4 + size)..)
    end
    [ name, values ]
  end

  def test_a_bmx_request_frames_whole_up_to_512_bytes_and_one_more_is_refused_unsent
    for_all(method(:bmx_request)) do |request|
      name, params = request.values_at(:name, :params)
      client = connected(RpmsRpc::BmxClient)
      if bmx_size(name, params) > BMX_LIMIT
        assert_refused(client, name, params)
      else
        body = client.build_bmx_message(name, params)
        assert_equal bmx_size(name, params), body.bytesize
        assert_equal [ name.b, params.map(&:b) ], read_bmx(body)
      end
    end
  end
end
