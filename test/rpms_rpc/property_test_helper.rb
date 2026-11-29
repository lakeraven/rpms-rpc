# frozen_string_literal: true

# Seeded property checks in plain Ruby, with no gem. A property is a
# generator, which builds one input from a Random, and a block that asserts
# what must hold for every such input. #for_all runs CASES inputs for each
# seed in SEEDS, so every run checks the same cases. A failure names its seed
# and case and prints the input escaped (String#inspect), so it can be rebuilt
# from the seed and read byte for byte.
module PropertyTestHelper
  SEEDS = [ 1, 2, 3, 463, 478, 480 ].freeze
  CASES = 150

  # Byte strings the parsers treat specially, by kind, all tagged binary.
  PLAIN = [ *("A".."Z"), *("0".."9"), " ", ",", ".", "-", "/", "~", "`" ].map(&:b).freeze
  MULTIBYTE = [ "é", "€", "😀", "\u{FFFD}", "\u{FEFF}" ].map(&:b).freeze # valid UTF-8
  INVALID = [ "\xC3", "\xE2\x82", "\xFF", "\x80", "\xED\xA0\x80", "\xC0\xAF" ].map(&:b).freeze
  CONTROLS = [ "\x00", "\x01", "\x04", "\t", "\x0c", "\x1b", "\x7f" ].map(&:b).freeze
  BREAKS = [ "\r\n", "\r", "\n", "\x1e", "\x1f" ].map(&:b).freeze
  CARET = "^".b
  ANY = (PLAIN + MULTIBYTE + INVALID + CONTROLS + BREAKS + [ CARET ] * 4).freeze

  # The control characters a CIA reply turns into a space, written out here
  # rather than read from the code under test: C0 and DEL, but not CR or LF.
  CONTROL_BYTE = /[\x00-\x09\x0b\x0c\x0e-\x1f\x7f]/n

  def for_all(generator, cases: CASES)
    SEEDS.each do |seed|
      random = Random.new(seed)
      cases.times do |index|
        input = generator.call(random)
        begin
          yield input
        rescue Minitest::Assertion, StandardError => e
          flunk "seed #{seed}, case #{index}: #{e.class}: #{e.message}\ninput: #{escaped(input)}"
        end
      end
    end
  end

  # The input with every String shown as bytes, so nothing invisible (a BOM,
  # a control character) or unprintable hides in the message.
  def escaped(input)
    case input
    when String then input.b.inspect
    when Array then "[#{input.map { |item| escaped(item) }.join(', ')}]"
    when Hash then "{#{input.map { |key, value| "#{key}: #{escaped(value)}" }.join(', ')}}"
    else input.inspect
    end
  end

  # Up to +max+ tokens drawn from +tokens+, as one binary String.
  def bytes(random, tokens = ANY, max: 12)
    Array.new(random.rand(0..max)) { tokens.sample(random: random) }.join.b
  end

  def valid_utf8?(raw) = raw.dup.force_encoding(Encoding::UTF_8).valid_encoding?
  def control?(raw) = raw.b.match?(CONTROL_BYTE)
end
