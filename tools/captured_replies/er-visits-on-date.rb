# frozen_string_literal: true

require "bigdecimal"
require "date"
require "rpms_rpc/api/emergency_room"
require "rpms_rpc/api/ddr_fileman"
require "rpms_rpc/fileman_date_parser"
require "rpms_rpc/server_clock"

# RpmsRpc::EmergencyRoom.visits_on(date:) read on the build as PROVIDER,TEST
# (rpms-rpc#1059). The build ships no ER visit, so setup files three through DDR
# FILER, the path openrpms#1255 proves stores an ER VISIT (#9009080):
# DEMO,PATIENT ONE (DFN 4) admitted today (the server's date) three hours ago,
# CHEST PAIN, departed HOME an hour ago; and DEMO,PATIENT TWO (DFN 99902) admitted
# yesterday at 14:10, ANKLE INJURY, not departed; and OSCAR,EMERSON (DFN 990015)
# admitted today at 01:10 with .01 filed as "<today>.0110", trailing zero kept, the
# way FilemanDateParser.format_datetime writes it: DDR FILER stores it as given,
# so its B index entry is a string subscript, after every number.
#
# The list reads the B index of .01 ADMISSION TIMESTAMP with PART set to the
# date: LIST^DIC lists every index value that starts with it, the numbers and
# then the string subscripts; each listed row is read back with
# EmergencyRoom.visit.
ER_DFN = 4
YESTERDAY_DFN = 99_902 # DEMO,PATIENT TWO
STRING_DFN = 990_015 # OSCAR,EMERSON
STATE = {} # rubocop:disable Style/MutableConstant -- setup records the server's date for the flows

# Canonical, as %DT files it: no trailing zeros. A value filed with them
# ("3261219.1410") is a string subscript in the B index, after every number.
def fm(time) = RpmsRpc::FilemanDateParser.format_datetime(time).sub(/(\.\d*?)0+\z/, "\\1").delete_suffix(".")
def minute(time) = Time.new(time.year, time.month, time.day, time.hour, time.min, 0)

def file_er_visit(values)
  rows = values.map { |field, value| { file: "9009080", field: field, iens: "+1,", value: value.to_s } }
  filed = RpmsRpc::DdrFileman.filer(mode: "ADD", rows: rows)
  abort "setup: DDR FILER did not file the ER visit: #{filed.inspect}" unless filed&.dig(:success)
  Integer(filed[:iens].fetch(1))
end

def setup_visits(session)
  RpmsRpc.configure { |cfg| cfg.client = session }
  now = minute(RpmsRpc::ServerClock.now(client: session))
  today = now.to_date
  yesterday = today - 1
  RpmsRpc::ContextScope.scoped(session, RpmsRpc::EmergencyRoom::CONTEXT) do
    file_er_visit(".01" => fm(now - 3 * 3600), ".02" => ER_DFN, ".05" => 3, ".25" => 176, "1" => "CHEST PAIN",
                  "6.1" => 164, "6.2" => fm(now - 3600))
    file_er_visit(".01" => fm(Time.new(yesterday.year, yesterday.month, yesterday.day, 14, 10, 0)),
                  ".02" => YESTERDAY_DFN, ".05" => 3, ".25" => 176, "1" => "ANKLE INJURY")
    file_er_visit(".01" => "#{RpmsRpc::FilemanDateParser.format_date(today)}.0110", ".02" => STRING_DFN, ".05" => 3,
                  "1" => "FEVER")
  end
  STATE[:today] = today
  {}
ensure
  RpmsRpc.reset!
end

# The lister call visits_on makes: the B index of .01, internal .01 and .02.
def list_part(date, max: 500, fields: ".01;.02")
  RpmsRpc::ContextScope.scoped(RpmsRpc.client, RpmsRpc::EmergencyRoom::CONTEXT) do
    RpmsRpc::DdrFileman.lister(file: "9009080", fields: fields, flags: "IP", max: max,
                               part: RpmsRpc::FilemanDateParser.format_date(date), xref: "B")
  end
end

# What visits_on(date:) does, before it exists: list the day, read each row back
# in admission order.
def visits_on(date)
  list_part(date)[:entries].sort_by { |e| [ BigDecimal(e[:pieces][0]), e[:ien].to_i ] }.map do |e|
    RpmsRpc::EmergencyRoom.visit(dfn: e[:pieces][1], visit_ien: e[:ien])
  end
end

CAPTURE = {
  rpc: "DDR LISTER", entry_point: "LISTC^DDR",
  signed_on_as: "PROVIDER,TEST (PROV123, a published demo pair)",
  access: "PROV123", verify: "PROV123!!",
  context: "CIAV VUECENTRIC",
  note: "Run on a throwaway container. Setup files three ER VISITs (#9009080) through DDR FILER before " \
        "the flows run: DFN 4 admitted today and departed, DFN 990015 admitted today with a non-canonical .01, " \
        "DFN 99902 admitted yesterday; the build ships none.",
  setup: ->(session) { setup_visits(session) },
  calls: [],
  flows: {
    "today" => { about: "visits_on(date: today): DFN 990015's visit (a string subscript) and DFN 4's, " \
                        "admitted and departed, both today; DFN 99902's, admitted yesterday, is not listed",
                 run: -> { visits_on(STATE.fetch(:today)) } },
    "empty_day" => { about: "visits_on(date: three days ago): no index value starts with that date",
                     run: -> { visits_on(STATE.fetch(:today) - 3) } },
    "lister_error" => { about: "DDR LISTER on #9009080 asking for a field the file does not have (99): " \
                                "the broker's [Errors] reply",
                        run: -> { list_part(STATE.fetch(:today), fields: ".01;99") } },
    "page_ends_on_the_date" => { about: "DDR LISTER on #9009080, PART today, max 1: one of today's rows " \
                                        "and a MORE marker",
                                 run: -> { list_part(STATE.fetch(:today), max: 1) } }
  }
}.freeze
