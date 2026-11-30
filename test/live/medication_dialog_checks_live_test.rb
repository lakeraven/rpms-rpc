# frozen_string_literal: true

require_relative "live_helper"
require_relative "wire_reads"
require "rpms_rpc/api/medication"
require "rpms_rpc/api/order"

# The checks VueCentric's medication dialog makes while a provider writes a
# prescription, as the provider (rpms-rpc#957), each checked against the
# file it reads or the routine's rule:
#
# - Medication.valid_schedule? (ORWDPS32 VALSCH): every inpatient
#   ADMINISTRATION SCHEDULE (#51.1) the dialog lists is valid, a name not on
#   #51.1 is not, and an outpatient schedule may be free text.
# - Medication.valid_quantity? (ORWDPS32 VALQTY): a positive number is, text
#   is not.
# - Medication.prescriber_authorization (ORWDPS32 AUTH): the provider is
#   authorized to write medication orders (NEW PERSON 53.1), USER,TEST is not.
# - Medication.dea_check_fails? (ORWDPS1 FAILDEA): aspirin needs no DEA check.
# - Medication.max_refills (ORWDPS2 MAXREF): the IHS refill rule, 3 for a
#   90-day supply of a drug that is not a controlled substance.
# - Order.orderable_inactive_message (ORWDXA ISACTOI): nil for an item with
#   no INACTIVATED date (#101.43 .1).
#
# Reads only.
class MedicationDialogChecksLiveTest < LiveSpec::Test
  include WireReads

  runs_as :provider

  DFN = 99_902 # DEMO,PATIENT TWO, the demo patient with the seeded aspirin prescription
  ASPIRIN = 1521 # ASPIRIN TAB,SA on ORDERABLE ITEMS (#101.43)
  ASPIRIN_DRUG = 32 # its dispense drug on DRUG (#50)
  OTHER_USER = 2 # USER,TEST, a user the build seeds without medication ordering
  SEED_CHANGED = "the seed may have changed: is this the demo image?"

  def test_schedules_the_pharmacy_accepts
    schedules = client.with_context(CPRS_CHART) { rows("ORWDPS1 SCHALL", DFN.to_s, "0") }.map { |r| pieces(r)[0] }.uniq
    on_file = listed("51.1", ".01").map { |e| e[:pieces][0] }
    refute_empty schedules, SEED_CHANGED
    schedules.first(10).each do |name|
      assert_includes on_file, name
      assert RpmsRpc::Medication.valid_schedule?(name), "#{name} is an inpatient schedule"
    end
    refute_includes on_file, "NOT A SCHEDULE"
    refute RpmsRpc::Medication.valid_schedule?("NOT A SCHEDULE")
    assert RpmsRpc::Medication.valid_schedule?("DAILY", setting: :outpatient)
  end

  def test_quantities
    assert RpmsRpc::Medication.valid_quantity?(90)
    assert RpmsRpc::Medication.valid_quantity?("2.5")
    refute RpmsRpc::Medication.valid_quantity?("ABC")
    refute RpmsRpc::Medication.valid_quantity?("-3")
  end

  def test_who_may_prescribe
    assert_equal "1", entry("200", client.duz, "53.1").dig("53.1", :internal), "the provider is authorized; #{SEED_CHANGED}"
    assert_equal({ authorized: true, reason: nil }, RpmsRpc::Medication.prescriber_authorization(client.duz))
    other = RpmsRpc::Medication.prescriber_authorization(OTHER_USER)
    refute other[:authorized]
    assert_match(/is not authorized to write medication orders\.\z/, other[:reason])
    refute RpmsRpc::Medication.dea_check_fails?(ASPIRIN, client.duz), "aspirin needs no DEA check"
  end

  def test_refills_and_an_active_item
    assert_equal 3, RpmsRpc::Medication.max_refills(DFN, drug_ien: ASPIRIN_DRUG, days_supply: 90, orderable_ien: ASPIRIN)
    thirty = RpmsRpc::Medication.max_refills(DFN, drug_ien: ASPIRIN_DRUG, days_supply: 30, orderable_ien: ASPIRIN)
    assert_operator thirty, :>, 3
    assert_operator thirty, :<=, 15
    assert_empty entry("101.43", ASPIRIN, ".1").dig(".1", :internal).to_s, "aspirin has no inactive date; #{SEED_CHANGED}"
    assert_nil RpmsRpc::Order.orderable_inactive_message(ASPIRIN)
  end
end
