# frozen_string_literal: true

require_relative "live_helper"
require_relative "wire_reads"

# The order reads VueCentric makes while it opens a medication order dialog,
# each checked against the file it reads: display groups (ORWDX DGNM), order
# dialogs and their forms (OREVNTX1 DLGIEN, ORWDXM FORMID), the quick-order
# tests (ORWDXM3 ISUDQO, ORIMO ISIVQO, ORWDPS2 QOGRP), one order's fields
# (ORWORR GETBYIFN), the controlled-substance check (ORDEA CSVALUE), the
# non-VA medication reasons (ORWPS REASON) and the days-supply limit
# (BEHORXF4 MAXDAYS). Parameters are the client's, from a recorded session.
# Read only.
class OrderDialogReadsLiveTest < LiveSpec::Test
  include WireReads

  runs_as :provider

  ORDER = 4 # DEMO,PATIENT TWO's seeded outpatient prescription, ASPIRIN TAB,SA 800MG
  NO_ORDER = 999_999_999
  INPATIENT_GROUPS = [ "UD RX", "I RX", "C RX" ].freeze # unit dose, inpatient and clinic medications (#100.98 SHORT NAME)

  # DGNM^ORWDX (ORWDX.m:202-204): the B index of DISPLAY GROUP (#100.98),
  # which holds both the NAME and the SHORT NAME; the client sends the short
  # name ("UD RX", "O RX").
  def test_display_group_by_name_is_its_entry
    groups = listed("100.98", ".01;3")
    [ "UD RX", "O RX" ].each do |short|
      group = groups.find { |g| g[:pieces][1] == short } || flunk("no #100.98 entry with short name #{short}")
      assert_equal group[:ien].to_s, value("ORWDX DGNM", short), "#{short} is #100.98 #{group[:ien]}"
      assert_equal group[:ien].to_s, value("ORWDX DGNM", group[:pieces][0]), "#{group[:pieces][0]} is #100.98 #{group[:ien]}"
    end
    assert_empty rows("ORWDX DGNM", "NO SUCH GROUP").reject(&:empty?)
  end

  # DLGIEN^OREVNTX1 (OREVNTX1.m:297-300): the B index of ORDER DIALOG (#101.41).
  def test_dialog_by_name_is_its_entry
    [ "PSJ OR PAT OE", "PSO OERR" ].each do |name|
      ien = value("OREVNTX1 DLGIEN", name)
      assert_equal name, entry("101.41", ien, ".01").dig(".01", :external)
    end
    assert_empty rows("OREVNTX1 DLGIEN", "NO SUCH DIALOG").reject(&:empty?)
  end

  # ISUDQO^ORWDXM3 (ORWDXM3.m:243-253, as OR*3.0*1022 left it): a quick
  # order (#101.41 TYPE Q) is unit dose when its display group is one of
  # INPATIENT_GROUPS. ISIVQO^ORIMO (ORIMO.m:37-45): IV when it is IV RX.
  # QOGRP^ORWDPS2 (ORWDPS2.m:230-248) reads the display group alone, so a
  # dialog answers it too. Each answer is checked against the entry's own
  # TYPE and DISPLAY GROUP: one quick order of every display group that has
  # one, and the stock unit dose, IV and outpatient dialogs. The build holds
  # no quick order in an inpatient group (openrpms#1389 removed the FOIA test
  # entries that were), so every quick order answers ISUDQO 0.
  def test_quick_order_kind_follows_its_display_group
    groups = listed("100.98", ".01;3").to_h { |g| [ g[:ien].to_s, g[:pieces][1] ] }
    dialogs = listed("101.41", ".01;4;5")
    quick_orders = dialogs.select { |d| d[:pieces][1] == "Q" }.uniq { |d| d[:pieces][2] }
    assert_includes quick_orders.map { |q| groups[q[:pieces][2]] }, "IV RX", "an IV RX quick order on #101.41"
    quick_orders.each do |quick|
      group = groups[quick[:pieces][2]]
      inpatient = INPATIENT_GROUPS.include?(group) ? "1" : "0"
      said = "#{quick[:pieces][0]}, display group #{group}"
      assert_equal inpatient, value("ORWDXM3 ISUDQO", quick[:ien].to_s), said
      assert_equal inpatient, value("ORWDPS2 QOGRP", quick[:ien].to_s), said
      assert_equal group == "IV RX" ? "1" : "0", value("ORIMO ISIVQO", quick[:ien].to_s), said
    end

    unit_dose, iv, outpatient = { "PSJ OR PAT OE" => "UD RX", "PSJI OR PAT FLUID OE" => "IV RX", "PSO OERR" => "O RX" }.map do |name, group|
      dialog = dialogs.find { |d| d[:pieces][0] == name } || flunk("no #{name} dialog")
      assert_equal [ "D", group ], [ dialog[:pieces][1], groups[dialog[:pieces][2]] ], "#{name} is the #{group} dialog"
      dialog[:ien].to_s
    end
    assert_equal "0", value("ORWDXM3 ISUDQO", unit_dose), "a dialog (TYPE D) is no quick order"
    assert_equal "0", value("ORIMO ISIVQO", iv), "a dialog (TYPE D) is no quick order"
    assert_equal "1", value("ORWDPS2 QOGRP", unit_dose), "QOGRP reads the display group alone"
    assert_equal "0", value("ORWDPS2 QOGRP", outpatient)
  end

  # FORMID^ORWDXM (ORWDXM.m:69-77): a dialog's WINDOW FORM ID (#101.41 field
  # 55); a quick order with none of its own takes its display group's DEFAULT
  # DIALOG's (#100.98 field 4). The build's one medication quick order is an
  # IV RX one.
  def test_a_quick_order_shares_its_groups_dialog_form
    unit_dose_form = value("ORWDXM FORMID", value("OREVNTX1 DLGIEN", "PSJ OR PAT OE"))
    assert_operator unit_dose_form.to_i, :>, 0
    refute_equal unit_dose_form, value("ORWDXM FORMID", value("OREVNTX1 DLGIEN", "PSO OERR")), "inpatient and outpatient medications are different forms"
    iv = listed("100.98", ".01;3;4").find { |g| g[:pieces][1] == "IV RX" } || flunk("no IV RX display group")
    quick = listed("101.41", ".01;4;5;55").find { |d| d[:pieces][1] == "Q" && d[:pieces][2] == iv[:ien].to_s } || flunk("no IV RX quick order on #101.41")
    assert_empty quick[:pieces][3], "#{quick[:pieces][0]} has no form of its own"
    iv_form = value("ORWDXM FORMID", iv[:pieces][2])
    assert_operator iv_form.to_i, :>, 0, "IV RX's default dialog has a form"
    assert_equal iv_form, value("ORWDXM FORMID", quick[:ien].to_s), "#{quick[:pieces][0]} opens the IV form"
  end

  # GETBYIFN^ORWORR (ORWORR.m:129): ~IFN;ACTION^GROUP^ENTERED^START^STOP^
  # STATUS^...^PROVIDER^PROVIDER NAME..., then the order text, each row
  # prefixed t. Checked against ORDER (#100).
  def test_one_order_reads_back_against_the_order_file
    got = rows("ORWORR GETBYIFN", ORDER.to_s)
    head = pieces(got.first)
    filed = entry("100", ORDER, "1;5;23")
    assert_match(/\A~#{ORDER};\d+\z/, head[0])
    assert_equal filed.dig("23", :internal), head[1], "piece 2 is DISPLAY GROUP"
    assert_equal filed.dig("5", :internal), head[5], "piece 6 is STATUS"
    assert_equal [ filed.dig("1", :internal), filed.dig("1", :external) ], head.values_at(9, 10), "pieces 10-11 are the provider"
    text = got.drop(1).map { |r| r.delete_prefix("t") }.join(" ")
    assert_includes text, "ASPIRIN TAB,SA", "DEMO,PATIENT TWO's seeded prescription"
    assert_match(/Quantity: 30 TAB Days: 30 Refills: 3/, text)

    stub = rows("ORWORR GETBYIFN", NO_ORDER.to_s)
    assert_equal "~#{NO_ORDER};1", pieces(stub.first)[0]
    assert pieces(stub.first)[1..11].all?(&:empty?), "an order not on file reads as an empty row: #{stub.inspect}"
  end

  # CSVALUE^ORDEA (ORDEA.m:13-25): 1 for a controlled substance. Aspirin is
  # not one.
  def test_aspirin_is_not_a_controlled_substance
    assert_equal "0", value("ORDEA CSVALUE", "#{ORDER};1")
    assert_equal "0", value("ORDEA CSVALUE", NO_ORDER.to_s), "an order not on file has no drug to check"
  end

  # REASON^ORWPS (ORWPS.m:161-164): the ORWD NONVA REASON list, N^text.
  def test_non_va_medication_reasons_are_the_parameters_list
    got = rows("ORWPS REASON").map { |r| pieces(r) }
    refute_empty got
    assert_equal (1..got.size).map(&:to_s), got.map(&:first), "numbered in order"
    assert_equal value("ORWU PARAM", "ORWD NONVA REASON"), got.first[1], "the parameter's first instance"
    assert_includes got.map { |r| r[1] }, "Medication prescribed by another provider."
  end

  # MAXDAYS^BEHORXF4 (BEHORXF4.m:34-45): BEHORX MAX DAYS SUPPLY for a drug
  # that is no controlled substance.
  def test_max_days_supply_is_the_sites_parameter
    expected = value("ORWU PARAM", "BEHORX MAX DAYS SUPPLY")
    assert_operator expected.to_i, :>, 0
    assert_equal expected, value("BEHORXF4 MAXDAYS", "1521"), "the orderable item the client sent"
  end
end
