# frozen_string_literal: true

require_relative "../client"
require_relative "../shape"
require_relative "../mappings"
require_relative "../fileman_date_parser"

module RpmsRpc
  # FileMan's audit trail of one entry (the AUDIT file, ^DIA): every edit of an
  # audited field, whichever path made it (a roll-and-scroll screen, DDR FILER,
  # any FileMan filer), with its time, user and old and new value.
  #
  # Underlying RPC: LKR FIELD AUDIT (RPC^LKRFAUD), which the openrpms build adds
  # in a context of its own, LKR FIELD AUDIT (openrpms docs/CLIENTS.md, "Reading
  # FileMan's audit trail"; DEVIATIONS.md, class addition). The demo image gives
  # that context to the provider role alone; any other role is refused. Reads only.
  module Audit
    extend self
    extend Shape::Declarable

    FILE_NUMBER = /\A\d+(\.\d+)?\z/
    ENTRY_NUMBER = /\A[1-9]\d*\z/

    # The audit trail of entry +ien+ of top-level file +file+:
    #
    #   field_audit(file: 9009080, ien: 12)
    #   => { fields:  { "1"     => { name: "PRESENTING COMPLAINT", audit: "YES, ALWAYS" },
    #                   "17.11" => { name: "INITIAL TRIAGE TIME", audit: :audit_off }, ... },
    #        entries: [{ at: Time, field: "1", user_duz: 206,
    #                    old_value: "CHEST PAIN", new_value: "ABDOMINAL PAIN" }, ...] }
    #
    # fields names every field of the file with its AUDIT attribute as FileMan
    # prints it ($$GET1^DID), or :audit_off for a field the data dictionary
    # does not audit: its edits leave no trail, so its history is unknown,
    # never "no changes". entries are the entry's audit records, oldest first,
    # values external as FileMan recorded them.
    #
    # nil for a file or entry number that is not one, without a call. The
    # routine's refusal (-1^why: no such top-level file, no FileMan READ access
    # to the file) and a reply whose header does not count its lines raise
    # Client::RpcError.
    def field_audit(file:, ien:)
      return nil unless file.to_s.match?(FILE_NUMBER) && ien.to_s.match?(ENTRY_NUMBER)

      mapping = DataMapper.field_audit
      client = RpmsRpc.client
      lines = mapping.in_context(client) { client.call_rpc_lines(mapping.rpc_name, file.to_s, ien.to_s) }
      parse(Array(lines).map(&:to_s))
    end
    shape :field_audit, resource: "audit", verb: "GET", path: "/files/{file}/entries/{ien}/audit"

    private

    # Line 0 is entries^fields or -1^why (RPC^LKRFAUD); then one
    # AUDIT^field^name^attribute line per field of the file, and one
    # ENTRY^date/time^field^DUZ^old value^new value line per audit entry.
    def parse(lines)
      header = lines.first.to_s
      raise Client::RpcError, RpmsRpc.sanitize_error("LKR FIELD AUDIT refused: #{header.split('^', 2).last}") if header.start_with?("-")

      count_entries, count_fields = header.split("^").map { |n| Integer(n, exception: false) }
      raise Client::RpcError, "LKR FIELD AUDIT answered no entries^fields header" if count_entries.nil? || count_fields.nil?

      fields = lines.grep(/\AAUDIT\^/).to_h do |line|
        _, number, name, attribute = line.split("^", 4)
        [ number, { name: name.to_s, audit: attribute.to_s.empty? ? :audit_off : attribute } ]
      end
      entries = lines.grep(/\AENTRY\^/).map { |line| entry(line) }
      unless fields.size == count_fields && entries.size == count_entries
        raise Client::RpcError, "LKR FIELD AUDIT counted #{count_entries} entries and #{count_fields} fields, " \
                                "and answered #{entries.size} and #{fields.size}"
      end

      { fields: fields, entries: entries }
    end

    def entry(line)
      _, at, field, duz, old_value, new_value = line.split("^", 6)
      { at: FilemanDateParser.parse_datetime_or_date(at), field: field, user_duz: duz.to_i,
        old_value: old_value.to_s, new_value: new_value.to_s }
    end
  end
end
