# frozen_string_literal: true

# The behavioral health summary answering a broker error: the \x01 flag after the sequence echo, then
# the CIAERR text. AMHG GET HEALTH SUMMARY is a GLOBAL ARRAY read, so on the gem's own path the error
# raises inside CiaClient#call_rpc_global_array; rpc:live's wire trace must record it as an error
# all the same. An error reply ends at the broker's end of data with no $C(31) sentinel, so the plain
# read below takes exactly the bytes the global-array read takes (read_global_array_raw returns that
# first piece). Captured as the BH provider test role from a build that predates openrpms#1503, where a
# print to a host file through GUIR^XBLM fails on YottaDB (openrpms#1392). Same patient and summary
# type as bh-print-displays.rb: QUEBEC,SAGE (DFN 990017), ADULT REGULAR. A read. rpms-rpc#957.
CAPTURE = {
  rpc: "AMHG GET HEALTH SUMMARY", entry_point: "HS^AMHGR",
  signed_on_as: "PROFILE,BH (PBH123, the BH provider test role's published demo pair)",
  access: "PBH123", verify: "PBH123!!", context: "AMHGRPC",
  note: "Synthetic demo data; a read. The reply is the broker's error, not data.",
  calls: [
    { name: "health_summary_error", inputs: [ "990017|ADULT REGULAR" ], expect_error: true,
      about: "health_summary(990017, type: \"ADULT REGULAR\")" }
  ]
}.freeze
