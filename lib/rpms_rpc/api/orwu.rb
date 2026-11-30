# frozen_string_literal: true

require_relative "../client"
require_relative "../context_scope"
require_relative "../mappings"
require_relative "../shape"

module RpmsRpc
  # ORWU DT (DT^ORWU) — FileMan date/time; also ORWD DT, ORWU VALDT and ORWU
  # EXTNAME, which bind OR CPRS GUI CHART through their mappings. Option: CIAV VUECENTRIC, one of
  # the options the pinned build registers this RPC under (OR CPRS GUI
  # CHART, OR BCMA ORDER COM, ORRCM REPORTING, CIAV VUECENTRIC, XHDXC
  # DESKTOP). DT^ORWU normalizes a midnight fragment, defaults %DT to "TS",
  # and runs ^%DT (ORWU.m:4-7). ^%DT's "-1" is not a datetime.
  module Orwu
    extend self
    extend Shape::Declarable

    DT_RPC = "ORWU DT"
    CONTEXT = "CIAV VUECENTRIC"

    # Option: CIAV VUECENTRIC. Sends X and %DT. flags defaults to "TS",
    # the routine's own default (ORWU.m:7). Returns the FileMan value, or
    # nil when the reply is empty or "-1". A broker RpcError is not rescued.
    def fileman_datetime(expression, flags: "TS", client: RpmsRpc.client)
      text = expression.to_s
      raise ArgumentError, "a FileMan date expression is required" if text.strip.empty?

      raw = in_context(client) { client.call_rpc(DT_RPC, text, flags.to_s) }
      value = raw.is_a?(Array) ? raw.first.to_s : raw.to_s
      value = value.strip
      return nil if value.empty? || value == "-1"

      value
    end
    shape :fileman_datetime, resource: "orwu", verb: "GET", path: "/orwu/fileman-datetime"

    # The FileMan date/time an order dialog turns a date expression into
    # ("T", "N", "T+1@08:00"): ORWD DT (DT^ORWD), ^%DT with %DT "TS", in OR
    # CPRS GUI CHART. nil for a string ^%DT rejects (its -1).
    def dialog_datetime(expression)
      text = expression.to_s
      raise ArgumentError, "a FileMan date expression is required" if text.strip.empty?

      fileman_or_nil("ORWD DT", DataMapper.orwd_datetime.fetch_scalar(text))
    end
    shape :dialog_datetime, resource: "orwu", verb: "GET", path: "/orwu/dialog-datetime"

    # A date expression validated as FileMan: ORWU VALDT (VALDT^ORWU), ^%DT
    # with +flags+ as %DT ("TX" when none, the routine's default), in OR CPRS
    # GUI CHART. nil for a string ^%DT rejects (its -1).
    def valid_datetime(expression, flags: "TX")
      text = expression.to_s
      raise ArgumentError, "a FileMan date expression is required" if text.strip.empty?

      fileman_or_nil("ORWU VALDT", DataMapper.orwu_valid_datetime.fetch_scalar(text, flags.to_s))
    end
    shape :valid_datetime, resource: "orwu", verb: "GET", path: "/orwu/valid-datetime"

    # The .01 of the entry +ien+ of FileMan file +file+, read through the
    # file's global root: ORWU EXTNAME (EXTNAME^ORWU), in OR CPRS GUI CHART.
    # nil when the entry or the file is not on file.
    def external_name(ien, file)
      return nil unless ien.to_s.match?(/\A[1-9]\d*\z/) && file.to_s.match?(/\A\d+(\.\d+)?\z/)

      name = DataMapper.orwu_external_name.fetch_scalar(ien.to_s, file.to_s).to_s
      name.empty? ? nil : name
    end
    shape :external_name, resource: "orwu", verb: "GET", path: "/orwu/{ien}/files/{file}/external-name"

    private

    # ^%DT's answer as a FileMan date/time String, nil for its -1 or an empty
    # reply. Anything else raises Client::RpcError.
    def fileman_or_nil(rpc, raw)
      text = raw.to_s
      return nil if text.empty? || text == "-1"
      raise Client::RpcError, RpmsRpc.sanitize_error("#{rpc} answered #{text.inspect}, not a FileMan date") unless text.match?(/\A\d{7}(\.\d{1,6})?\z/)

      text
    end

    def in_context(client, &block)
      ContextScope.scoped(client, CONTEXT, &block)
    end
  end
end
