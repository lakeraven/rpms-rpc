# frozen_string_literal: true

require "rpms_rpc/fileman_date_parser"
require "rpms_rpc/server_clock"

module LiveSpec
  # Gives one due unit-dose dose through the stock PSB RPCs, signed on as the
  # nurse, in the order the BCMA client calls the server (openrpms
  # test/bcma_unit_dose.rb, MODE give; openrpms#1230): PSB SCANPT (the
  # wristband, here by DFN), PSB GETORDERTAB (the due list), PSB SCANMED (the
  # medication, by its dispense drug's name), PSB VALIDATE ORDER, then PSB
  # TRANSACTION (MEDPASS, GIVEN), every value read from the due list and the
  # scan as the client takes them. The gem has no write for this: a live spec
  # and a capture make the dose with it, then read it back.
  #
  # The due list covers the time it is asked plus or minus 12 hours, so the
  # first ungiven unit-dose dose is looked for now, then a day and two days on.
  module BcmaGive
    CONTEXT = "PSB GUI CONTEXT - USER"

    # The dose given, or nil when the due list holds no ungiven unit-dose dose:
    #   { order: "1U", scheduled: "3261203.1", log_ien: 1, drug: "ASPIRIN", validate:, transaction: }
    # Raises when a call answers a refusal.
    def self.give_due_dose(client, dfn:)
      psb = ->(name, *params) { client.with_context(CONTEXT) { client.call_rpc(name, *params) }.to_a.map(&:to_s) }
      due = due_dose(psb, dfn.to_s, RpmsRpc::ServerClock.now(client: client))
      return nil unless due

      row, dd = due.values_at(:row, :dd)
      scan = psb.call("PSB SCANPT", "#{dfn}^^DF")
      raise "PSB SCANPT did not answer DFN #{dfn}: #{scan.first(3).inspect}" unless scan[1] == dfn.to_s

      med = psb.call("PSB SCANMED", dd[2], "UDTAB", dfn.to_s)
      raise "PSB SCANMED #{dd[2]} answered no dispense drug #{dd[1]}: #{med.inspect}" unless med.any? { |r| r.split("^")[0..1] == [ "DD", dd[1] ] }

      # EN^PSBVDLVL: DFN, order number, type, scheduled time, tab, IV unique id, the log's status for the time,
      # the order's status as the due list showed it, and the action the nurse takes (G).
      validate = psb.call("PSB VALIDATE ORDER", dfn.to_s, row[2], row[3], row[13], "UDTAB", "", row[12], row[21], "G")
      raise "PSB VALIDATE ORDER refused the dose: #{validate.inspect}" if validate.any? { |r| r.start_with?("-1^") }

      # RPC^PSBML: header <new entry>^MEDPASS^<instructor>; PSBREC(0..9) the patient, order, schedule type, action
      # status, orderable item, scheduled time, PRN reason, comment, injection site, tab^IV unique id; PSBREC(10) each
      # dispense drug as DD^<drug>^<doses ordered>^<doses given>^<unit, free text>.
      rec = { 0 => dfn.to_s, 1 => row[1], 2 => row[4], 3 => "G", 4 => row[14], 5 => row[13], 6 => "", 7 => "", 8 => "",
              9 => "UDTAB^", 10 => [ "DD", dd[1], dd[3], dd[3], "" ].join("^") }
      transaction = psb.call("PSB TRANSACTION", "+1^MEDPASS^", rec)
      filed = transaction.find { |r| r.start_with?("1^") }
      raise "PSB TRANSACTION did not file the dose: #{transaction.inspect}" unless filed

      { order: row[1], scheduled: row[13], log_ien: Integer(filed.split("^")[2]), drug: dd[2],
        validate: validate, transaction: transaction }
    end

    # The first unit-dose row on the due list with no action for its time (EN^PSBVDLUD: ^2 order, ^4 type, ^13 the
    # log's status for this time, ^14 the scheduled time), with its first dispense drug line (DD^<ien>^<name>^<units>).
    def self.due_dose(psb, dfn, now)
      [ "", *[ 1, 2 ].map { |days| RpmsRpc::FilemanDateParser.format_datetime(now + (days * 86_400)) } ].each do |at|
        rows = psb.call("PSB GETORDERTAB", dfn, "UDTAB", at)
        rows.each_with_index do |line, i|
          row = line.split("^", -1)
          next unless row[0] == dfn && row[3] == "U" && row[12].to_s.empty? && !row[13].to_s.empty?

          dd = rows[(i + 1)..].take_while { |r| !r.start_with?("#{dfn}^") }.find { |r| r.start_with?("DD^") }
          return { row: row, dd: dd.split("^", -1) } if dd
        end
      end
      nil
    end
    private_class_method :due_dose
  end
end
