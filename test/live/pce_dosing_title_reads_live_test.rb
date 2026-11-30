# frozen_string_literal: true

require_relative "live_helper"
require_relative "wire_reads"
require "rpms_rpc/api/encounter"
require "rpms_rpc/api/medication"
require "rpms_rpc/api/order"
require "rpms_rpc/api/progress_note"

# The encounter, dosing, order and note-title reads VueCentric makes around a
# visit, a prescription and a note, as the provider (rpms-rpc#957), each
# checked against the file it reads or the routine's rule:
#
# - Encounter.cpt_mappings (ORWPCE HASCPT): an item maps to a CPT exactly
#   when its PCE CODE MAPPING (#811.1) names one.
# - Encounter.field_codes (ORWPCE GET SET OF CODES): the data dictionary's
#   set, as BGOUTL3 GETSET reads it too.
# - Medication.default_days_supply (ORWDPS1 DFLTSPLY): within the site's
#   BEHORX MAX DAYS SUPPLY.
# - Medication.quantity_for_days (ORWDPS2 DAY2QTY): days x doses a day x
#   units, the doses a day from the schedule's FREQUENCY (#51.1, 2); none for
#   a schedule with no frequency.
# - Order.controlled_substance? (ORDEA CSVALUE): the seeded aspirin order is
#   none, and another patient's order answers nil.
# - ProgressNote.personal_titles (TIU PERSONAL TITLE LIST): the user's
#   PERSONAL DOCUMENT TYPE LIST (#8925.98).
# - ProgressNote.document_parameters (TIU GET DOCUMENT PARAMETERS): the TIU
#   DOCUMENT PARAMETERS (#8925.95) entry the title has or inherits.
#
# Reads only.
class PceDosingTitleReadsLiveTest < LiveSpec::Test
  include WireReads

  runs_as :provider

  DFN = 99_902 # DEMO,PATIENT TWO, the demo patient with the seeded aspirin prescription
  ASPIRIN = 1521 # ASPIRIN TAB,SA on ORDERABLE ITEMS (#101.43)
  ASPIRIN_DRUG = 32 # its dispense drug on DRUG (#50)
  ORDER = 4 # DEMO,PATIENT TWO's seeded prescription
  ADVERSE_REACTION = 17 # the ADVERSE REACTION/ALLERGY title, which has no parameters of its own
  SEED_CHANGED = "the seed may have changed: is this the demo image?"

  def test_an_item_maps_to_a_cpt_when_its_code_mapping_names_one
    topic = listed("9999999.09", ".01").first || flunk("no EDUCATION TOPICS (#9999999.09) entry; #{SEED_CHANGED}")
    factor = listed("9999999.64", ".01").first || flunk("no HEALTH FACTORS (#9999999.64) entry; #{SEED_CHANGED}")
    items = [ "#{topic[:ien]};AUTTEDT(", "#{factor[:ien]};AUTTHF(" ]
    mapped = listed("811.1", ".01;.05").reject { |m| m[:pieces][1].to_s.empty? }.map { |m| m[:pieces][0] }
    assert_equal items.to_h { |item| [ item, mapped.include?(item) ] }, RpmsRpc::Encounter.cpt_mappings(items)
  end

  def test_a_set_of_codes_is_the_data_dictionarys
    codes = RpmsRpc::Encounter.field_codes("9000010.16", ".06")
    assert_includes codes, { code: "3", text: "Good" }
    assert_equal rows("BGOUTL3 GETSET", "9000010.16", ".06"), codes.map { |c| "#{c[:code]}^#{c[:text]}" }
    assert_equal [ { code: "@", text: "(None selected)" } ] + codes, RpmsRpc::Encounter.field_codes("9000010.16", ".06", with_none: true)
    assert_empty RpmsRpc::Encounter.field_codes("9000010.16", ".01"), "TOPIC is a pointer, no set of codes"
  end

  def test_the_default_days_supply_is_within_the_sites_maximum
    days = RpmsRpc::Medication.default_days_supply(DFN, drug_ien: ASPIRIN_DRUG, orderable_ien: ASPIRIN, doses: [ { units: "1", schedule: "Q2H" } ])
    refute_nil days, SEED_CHANGED
    assert_operator days, :>, 0
    assert_operator days, :<=, value("ORWU PARAM", "BEHORX MAX DAYS SUPPLY").to_i
  end

  def test_a_quantity_is_days_by_doses_a_day_by_units
    schedules = listed("51.1", ".01;2")
    assert(schedules.any? { |s| s[:pieces][1].to_i.positive? }, "a schedule with a frequency on #51.1; #{SEED_CHANGED}")
    schedules.each do |schedule|
      name, minutes = schedule[:pieces][0], schedule[:pieces][1].to_i
      [ 1, 2 ].each do |units|
        got = RpmsRpc::Medication.quantity_for_days(DFN, drug_ien: ASPIRIN_DRUG, days_supply: 30, doses: [ { units: units.to_s, schedule: name } ])
        if minutes.positive?
          assert_equal 30 * (1440 / minutes) * units, got, "#{units} every #{minutes} minutes (#{name}) for 30 days"
        else
          assert_nil got, "#{name} has no frequency on #51.1"
        end
      end
    end
  end

  def test_the_controlled_substance_check_reads_only_the_patients_order
    special = entry("50", ASPIRIN_DRUG, "3").dig("3", :internal).to_s
    refute_match(/[1-5]/, special, "aspirin carries no controlled substance schedule")
    refute RpmsRpc::Order.controlled_substance?(DFN, ORDER)

    others = listed("100", ".02").reject { |o| o[:pieces][0] == "#{DFN};DPT(" }
    other = others.first || flunk("an order of another patient on #100; #{SEED_CHANGED}")
    assert_nil RpmsRpc::Order.controlled_substance?(DFN, other[:ien]), "order #{other[:ien]} is #{other[:pieces][0]}'s"
    assert_nil RpmsRpc::Order.controlled_substance?(DFN, 999_999_999)
  end

  def test_personal_titles_are_the_users_list
    lists = listed("8925.98", ".01;.02").select { |l| l[:pieces][0] == client.duz.to_s && l[:pieces][1] == "3" }
    got = RpmsRpc::ProgressNote.personal_titles
    if lists.empty?
      assert_equal({ titles: [], default: nil }, got, "PROFILE,MD keeps no personal list of progress note titles")
    else
      items = listed("8925.981", ".01", iens: ",#{lists.first[:ien]},").map { |i| i[:pieces][0].to_i }
      got[:titles].each { |title| assert_includes items, title[:ien] }
    end
  end

  def test_document_parameters_are_the_titles_own_or_inherited
    filed = listed("8925.95", ".01;.02;.03;.04;.1")
    refute_empty filed, SEED_CHANGED
    filed.each do |row|
      title, release, mas, author, multiple = row[:pieces]
      got = RpmsRpc::ProgressNote.document_parameters(title)
      assert_equal title.to_i, got[:defined_on]
      assert_equal [ release == "1", RpmsRpc::ProgressNote::MAS_VERIFICATION.fetch(mas.to_s.empty? ? "0" : mas), author == "1", multiple == "1" ],
                   got.values_at(:require_release, :require_mas_verification, :require_author_to_sign, :multiple_per_visit), "title #{title}"
    end
    inherited = RpmsRpc::ProgressNote.document_parameters(ADVERSE_REACTION)
    refute_includes filed.map { |r| r[:pieces][0] }, ADVERSE_REACTION.to_s, SEED_CHANGED
    assert_equal RpmsRpc::ProgressNote.document_parameters(inherited[:defined_on]), inherited, "the class's parameters"
    assert_nil RpmsRpc::ProgressNote.document_parameters(999_999)
  end
end
