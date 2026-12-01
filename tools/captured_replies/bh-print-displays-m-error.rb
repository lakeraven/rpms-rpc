# frozen_string_literal: true

# Three behavioral health print displays answering an M error AS DATA: under the \x00 ack, after the
# typed header row, the row MERR^AMHGU writes ("M ERROR|MUMPS error: ..."), with no \x01 flag. Captured
# as the BH provider test role from a build that predates openrpms#1503, where each print to a host file
# through GUIR^XBLM fails on YottaDB (openrpms#1392): the first in a session at QUIT^%ZIS6 (IONOTOPEN),
# each later one writing to the file the first left open (ENO9, "Bad file descriptor"). Same records as
# bh-print-displays.rb: QUEBEC,SAGE (DFN 990017), her PCC problem 47 and her MHSS record 1's full
# encounter form. The PCC problem display runs first, as in the read catalogue. Reads only. rpms-rpc#957.
CAPTURE = {
  rpc: "AMHG GET FACE SHEET", entry_point: "FS^AMHGR",
  signed_on_as: "PROFILE,BH (PBH123, the BH provider test role's published demo pair)",
  access: "PBH123", verify: "PBH123!!", context: "AMHGRPC",
  note: "Synthetic demo data; every call is a read. Each reply is an M error the build answers as data.",
  calls: [
    { name: "pcc_problem_display", rpc: "AMHG GET PCC PROB DD", inputs: [ "47" ], global_array: true,
      about: "pcc_problem_display(990017, 47), the first print in the session" },
    { name: "encounter_form", rpc: "AMHG PRINT ENCOUNTER FORM", inputs: [ "1|F" ], global_array: true,
      about: "encounter_form(990017, 1)" },
    { name: "face_sheet", inputs: [ "990017" ], global_array: true, about: "face_sheet(990017)" }
  ]
}.freeze
