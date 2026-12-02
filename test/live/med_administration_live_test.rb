# frozen_string_literal: true

require_relative "live_helper"
require_relative "bcma_give"
require "rpms_rpc/api/bcma"
require "rpms_rpc/server_clock"

# Bcma.med_administrations reads BCMA MEDICATION LOG (#53.79) through BCMA's
# cover sheet, PSB COVERSHEET1, under PSB GUI CONTEXT - USER, which the build
# gives the nurse role alone (rpms-rpc#753). The spec gives PAPA,BLAIR's due
# unit-dose dose through the stock PSB RPCs in its setup, as the BCMA client
# does (test/live/bcma_give.rb; openrpms#1230), and reads it back against its
# order: given, by this nurse, at the time she gave it. That other roles are
# refused the read is role_refusal_live_test.rb.
#
# The dose needs an ACTIVE unit-dose order on the patient's due list, which
# only the pharmacist's roll-and-scroll verification makes (PSJU VBW; no RPC).
# No release seeds one yet (openrpms#1596), so on a published image the spec
# skips by that issue; on a container given the order through openrpms's
# test/bcma_unit_dose_build_level.sh steps it runs.
#
# WRITES against a disposable local container only.
class MedAdministrationLiveTest < LiveSpec::Test
  runs_as :nurse
  proves "S-RX-05.1"
  writes!

  PATIENT = 990_016  # PAPA,BLAIR, the synthetic panel patient openrpms#1230 gives the dose to
  OTHER = 99_902     # DEMO,PATIENT TWO, another demo patient

  def test_a_dose_given_through_bcma_is_recorded_against_its_order_by_the_nurse_at_the_time_she_gave_it
    before = RpmsRpc::ServerClock.now(client: client) - 60
    given = LiveSpec::BcmaGive.give_due_dose(client, dfn: PATIENT)
    unless given
      skip_tracked("openrpms#1596", "PAPA,BLAIR's due list holds no unit-dose dose to give: no release seeds an " \
                                    "ACTIVE unit-dose order, and none can be made over the broker")
    end
    after = RpmsRpc::ServerClock.now(client: client) + 60

    doses = RpmsRpc::Bcma.med_administrations(dfn: PATIENT, order_ien: given[:order])

    dose = doses.find { |d| d.ien == given[:log_ien] }
    refute_nil dose, "BCMA MEDICATION LOG entry #{given[:log_ien]} on order #{given[:order]}: #{doses.inspect}"
    assert_equal given[:order], dose.order_ien, "recorded against the order the dose was given for"
    assert_equal :given, dose.status
    assert_equal client.duz.to_i, dose.nurse_duz, "given by the signed-on nurse"
    refute_nil dose.nurse_initials, "the nurse's initials are on file"
    assert_operator dose.action_at, :>=, before, "recorded at the give, not before it"
    assert_operator dose.action_at, :<=, after
    refute_empty dose.medication
    assert_equal [ given[:order] ], doses.map(&:order_ien).uniq, "order_ien: keeps that order's doses only"
    refute_includes RpmsRpc::Bcma.med_administrations(dfn: OTHER).map(&:ien), dose.ien, "another patient's read holds none of hers"
    puts "\n#{role}: #{dose.medication} order #{dose.order_ien} #{dose.status} by DUZ #{dose.nurse_duz} " \
         "(#{dose.nurse_initials}) at #{dose.action_at}, #53.79 entry #{dose.ien}"
  end
end
