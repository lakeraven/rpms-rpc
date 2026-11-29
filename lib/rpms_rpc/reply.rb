# frozen_string_literal: true

module RpmsRpc
  # The lines of one RPC reply, as every client's #call_rpc returns them.
  #
  # An Array of UTF-8 Strings, so every existing caller (first, map, join,
  # indexing) works unchanged. What it adds is one fact a plain Array cannot
  # carry: whether any line had to be altered to become valid UTF-8, and which.
  #
  # CHARSET: the wire carries stored bytes untranscoded (rpms-rpc#476). A live
  # read of a stored 0xB7 bullet (#8994 XWB CREATE CONTEXT's description)
  # arrives as that one byte over CIA and over BMX on YottaDB, never as the
  # UTF-8 pair C2 B7 (test/fixtures/wire_charset/). One byte cannot tell
  # Latin-1 from Windows-1252, so no site charset is declared: a reply is read
  # as UTF-8, and a byte that is not is replaced and reported as altered.
  # XWB on IRIS has not been read this way yet.
  #
  # Altered text must never read as verified identity. A host that matches on
  # reply text (an allergen name, a patient name) asks #altered? and refuses
  # an altered line. The flag lives on this object. Every non-mutating
  # transform (map, select, reject, +, -, &, |, *, [], slice, first, last,
  # take, drop, reverse, rotate, sort, sort_by, uniq, compact, flatten, zip,
  # each_slice ...) returns a plain Array and drops it, so ask the reply
  # before transforming it, or carry RpmsRpc::Reply.altered?(reply) forward
  # yourself. The gem's own readers do that for you: a DataMapper row read
  # from an altered line says `altered: true`, and a value read from an
  # altered reply is a Text that answers altered? (rpms-rpc#478). Allergy
  # and Patient.lookup rows also say `altered: false` when clean.
  #
  # A Reply is FROZEN, along with its lines, and is built only through
  # Reply.from_wire: shifting a header off a reply would leave altered_lines
  # pointing at the wrong row, and appending a raw line would read as
  # unaltered. Build a new one (from_wire(reply.drop(1)) does not keep the
  # flag, from_wire(reply) does) instead of mutating.
  class Reply < Array
    REPLACEMENT = "�"
    # Control characters (and DEL) the CIA reply path has always turned into a
    # space. It is an alteration, so it is reported. CR and LF are NOT in the
    # set: they are line terminators, and turning one into a space would join
    # two lines into one (a marker or a second allergy folded into a field of
    # the first row) and flag a clean blob as altered.
    CONTROL = /[\x00-\x09\x0b\x0c\x0e-\x1f\x7f]/

    # Zero-based indexes of the lines that were altered.
    attr_reader :altered_lines

    # A reply that arrives as ONE blob rather than as lines (a GLOBAL ARRAY
    # read, a bare String seed): a String that carries the same flag. It is a
    # String, so every caller that splits, matches or joins it keeps working;
    # String#split and friends return plain Strings and drop the flag, so
    # ask it first (RpmsRpc::Reply.altered?(text)).
    class Text < String
      def altered? = @altered == true

      # True when the alteration left no trace to find: control characters
      # become a space, so no line of the blob can be singled out. Every line
      # of such a blob is altered.
      def unlocated? = @unlocated == true
    end

    # lines: the reply's lines, any encoding. controls: true also replaces
    # control characters with a space (the CIA reply grammar). Passing a Reply
    # keeps the alterations it already carries: wrapping an altered reply a
    # second time must never launder the flag.
    #
    # altered: indexes the caller already knows were altered (a blob that was
    # split into lines keeps the evidence of the blob). A Text element that
    # altered something marks its own index, so wrapping it never launders it.
    def self.from_wire(lines, controls: false, altered: [])
      altered = (lines.is_a?(Reply) ? lines.altered_lines : []) + Array(altered)
      decoded = Array(lines).each_with_index.map do |line, index|
        next line unless line.is_a?(String)

        text, changed = decode(line, controls)
        altered << index if changed || (line.is_a?(Text) && line.altered?)
        text.freeze
      end
      reply = new(decoded)
      reply.instance_variable_set(:@altered_lines, altered.uniq.sort.freeze)
      reply.freeze
    end
    private_class_method :new, :[]

    # A blob as valid UTF-8 text with the same flag. A Text passes through
    # unchanged, so it is never decoded (and so never laundered) twice.
    # altered: true when the caller already knows the text was altered (a
    # value read from an altered reply).
    def self.text(raw, controls: false, altered: false)
      return raw if raw.is_a?(Text)

      decoded, changed, unlocated = decode(raw.to_s, controls)
      text = Text.new(decoded)
      text.instance_variable_set(:@altered, changed || altered)
      text.instance_variable_set(:@unlocated, unlocated)
      text.freeze
    end

    # True only for a Reply or Text that altered something; false for
    # anything else, including a plain Array or String.
    def self.altered?(reply) = (reply.is_a?(Reply) || reply.is_a?(Text)) && reply.altered?

    # The indexes of +lines+ (the split of +blob+) that are altered: none for
    # anything that is not an altered Text; every line when the alteration left
    # no trace (control characters); otherwise the lines holding the
    # replacement character, which also flags a literal U+FFFD in stored data
    # beside a real alteration. That errs toward "altered", the safe way.
    # Bytes are compared, so lines in any encoding work.
    def self.altered_indexes(blob, lines)
      return [] unless altered?(blob)
      return lines.each_index.to_a if blob.is_a?(Text) && blob.unlocated?

      lines.each_index.select { |i| lines[i].b.include?(REPLACEMENT.b) }
    end

    # [lines, altered_indexes] for any reply a client can hand back: a Reply,
    # a plain Array, a Text, a plain String or nil. The lines are a plain
    # Array of valid UTF-8 Strings; the indexes name the ones whose text was
    # replaced. For a blob (Text) the replacement character is the evidence:
    # a line holding it counts as altered whenever the blob was, which also
    # flags a literal U+FFFD in stored data beside a real alteration. That
    # errs toward "altered", the safe way.
    def self.lines_with_altered(response)
      case response
      when nil then [ [], [] ]
      when Reply then [ response.to_a, response.altered_lines ]
      when Array
        reply = from_wire(response)
        [ reply.to_a, reply.altered_lines ]
      else
        blob = text(response)
        lines = blob.split(/\r?\n/)
        [ lines, altered_indexes(blob, lines) ]
      end
    end

    def self.decode(line, controls)
      text = line.dup.force_encoding(Encoding::UTF_8)
      changed = false
      unlocated = false
      unless text.valid_encoding?
        text = text.scrub(REPLACEMENT)
        changed = true
      end
      if controls && text.match?(CONTROL)
        text = text.gsub(CONTROL, " ")
        changed = true
        unlocated = true
      end
      [ text, changed, unlocated ]
    end
    private_class_method :decode

    def initialize(*)
      super
      @altered_lines = [].freeze
    end

    def altered? = !altered_lines.empty?

    # A copy of a frozen Reply would be an unfrozen Reply holding the same
    # indexes, and shifting a header off it would leave altered_lines pointing
    # at the wrong line. A copy is a plain Array: it says plainly that the flag
    # is not carried (ask the reply first).
    def dup = to_a
    def clone(freeze: nil) = to_a
  end
end
