# frozen_string_literal: true

require "rpms_rpc/api/order"

# The signing dialog's print and order check reads VueCentric makes (ORWD2
# DEVINFO, ORWDXC DISPLAY and ORWDXC SESSION, each in OR CPRS GUI CHART),
# recorded as flows as the provider test role on the YottaDB demo release:
# what prints for DEMO,PATIENT TWO's (DFN 2) seeded prescription (order 4)
# released and signed at DEMO IHS CLINIC (#44 3), and the same asked under
# DEMO,PATIENT ONE (DFN 4), whose order it is not; the order checks the PSO
# dialog shows for a patient over 65 (DFN 990034) and for DFN 2; and the
# session checks of DFN 4's unreleased order 1, and the same asked under DFN
# 2. Reads only. rpms-rpc#957.
Order = RpmsRpc::Order
CAPTURE = {
  rpc: "ORWD2 DEVINFO", entry_point: "DEVINFO^ORWD2",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!", context: "CIAV VUECENTRIC",
  note: "Synthetic demo data; every flow is a read.",
  flows: {
    "print_released" => { about: "Order.copies_to_print(2, 3, { \"4;1\" => :released })",
                          run: -> { Order.copies_to_print(2, 3, { "4;1" => :released }) } },
    "print_signed" => { about: "Order.copies_to_print(2, 3, { \"4;1\" => :signed })",
                        run: -> { Order.copies_to_print(2, 3, { "4;1" => :signed }) } },
    "print_other_patient" => { about: "Order.copies_to_print(4, 3, { \"4;1\" => :released }), an order of another patient",
                               run: -> { Order.copies_to_print(4, 3, { "4;1" => :released }) } },
    "display_over_65" => { about: "Order.display_checks(990034, \"PSO\"), a patient over 65",
                           run: -> { Order.display_checks(990_034, "PSO") } },
    "display_none" => { about: "Order.display_checks(2, \"PSO\")", run: -> { Order.display_checks(2, "PSO") } },
    "session_unreleased" => { about: "Order.session_checks(4, [\"1;1\"]), an unreleased order",
                              run: -> { Order.session_checks(4, [ "1;1" ]) } },
    "session_other_patient" => { about: "Order.session_checks(2, [\"1\"]), an order of another patient",
                                 run: -> { Order.session_checks(2, [ "1" ]) } }
  }
}.freeze
