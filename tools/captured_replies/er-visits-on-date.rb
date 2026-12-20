# frozen_string_literal: true

require "date"
require "rpms_rpc/api/emergency_room"
require "rpms_rpc/api/ddr_fileman"
require "rpms_rpc/fileman_date_parser"
require "rpms_rpc/server_clock"

# RpmsRpc::EmergencyRoom.visits_on(date:) read on the build as PROVIDER,TEST
# (rpms-rpc#1059). The build ships no ER visit, so setup files two through DDR
# FILER, the path openrpms#1255 proves stores an ER VISIT (#9009080):
# DEMO,PATIENT ONE (DFN 4) admitted today (the server's date) three hours ago,
# CHEST PAIN, departed HOME an hour ago; and DEMO,PATIENT TWO (DFN 99902) admitted
# yesterday at 14:10, ANKLE INJURY, not departed.
#
# The list walks the B index of .01 ADMISSION TIMESTAMP from the date (LIST^DIC
# starts after FROM, and .01 always carries a time) and stops at the first row
# past it; each listed row is read back with EmergencyRoom.visit.
ER_DFN = 4
YESTERDAY_DFN = 99_902 # DEMO,PATIENT TWO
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
  end
  STATE[:today] = today
  {}
ensure
  RpmsRpc.reset!
end

# The lister call visits_on makes: the B index of .01, internal .01 and .02.
def list_from(date, max: 500, fields: ".01;.02")
  RpmsRpc::ContextScope.scoped(RpmsRpc.client, RpmsRpc::EmergencyRoom::CONTEXT) do
    RpmsRpc::DdrFileman.lister(file: "9009080", fields: fields, flags: "IP", max: max,
                               from: RpmsRpc::FilemanDateParser.format_date(date), xref: "B")
  end
end

# What visits_on(date:) does, before it exists: list, keep the rows on the date,
# read each back.
def visits_on(date)
  day = RpmsRpc::FilemanDateParser.format_date(date)
  listed = list_from(date)
  listed[:entries].take_while { |e| e[:pieces][0].to_s[0, 7] == day }.map do |e|
    RpmsRpc::EmergencyRoom.visit(dfn: e[:pieces][1], visit_ien: e[:ien])
  end
end

CAPTURE = {
  rpc: "DDR LISTER", entry_point: "LISTC^DDR",
  signed_on_as: "PROVIDER,TEST (PROV123, a published demo pair)",
  access: "PROV123", verify: "PROV123!!",
  context: "CIAV VUECENTRIC",
  note: "Run on a throwaway container. Setup files two ER VISITs (#9009080) through DDR FILER before " \
        "the flows run: DFN 4 admitted today and departed, DFN 99902 admitted yesterday; the build ships none.",
  setup: ->(session) { setup_visits(session) },
  calls: [],
  flows: {
    "today" => { about: "visits_on(date: today): DFN 4's visit, admitted and departed today; " \
                        "DFN 99902's, admitted yesterday, is not listed",
                 run: -> { visits_on(STATE.fetch(:today)) } },
    "empty_day" => { about: "visits_on(date: three days ago): the B walk reaches only later visits",
                     run: -> { visits_on(STATE.fetch(:today) - 3) } },
    "lister_error" => { about: "DDR LISTER on #9009080 asking for a field the file does not have (99): " \
                                "the broker's [Errors] reply",
                        run: -> { list_from(STATE.fetch(:today), fields: ".01;99") } },
    "page_ends_on_the_date" => { about: "DDR LISTER on #9009080 from the day before yesterday, max 1: one row " \
                                        "admitted yesterday and a MORE marker",
                                 run: -> { list_from(STATE.fetch(:today) - 2, max: 1) } }
  }
}.freeze
