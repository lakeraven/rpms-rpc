# frozen_string_literal: true

require_relative "live_helper"
require_relative "wire_reads"
require "rpms_rpc/api/order"
require "rpms_rpc/api/medication"

# The lookups VueCentric's order dialogs make as they open, as the provider
# (rpms-rpc#957), each checked against the file it reads:
#
# - Order.dialog_ien (OREVNTX1 DLGIEN): a dialog's name is its ORDER DIALOG
#   (#101.41) entry.
# - Order.iv_quick_order? (ORIMO ISIVQO): true exactly for a TYPE Q dialog of
#   the IV RX display group (#100.98), checked on one quick order of every
#   group and on the medication dialogs themselves.
# - Medication.schedules (ORWDPS1 SCHALL): each schedule offered is an
#   ADMINISTRATION SCHEDULE (#51.1) entry.
#
# Reads only.
class OrderDialogLookupsLiveTest < LiveSpec::Test
  include WireReads

  runs_as :provider

  DFN = 99_902 # DEMO,PATIENT TWO
  SEED_CHANGED = "the seed may have changed: is this the demo image?"

  def test_a_dialog_by_name_is_its_entry
    [ "PSJ OR PAT OE", "PSO OERR", "PSJI OR PAT FLUID OE" ].each do |name|
      ien = RpmsRpc::Order.dialog_ien(name)
      refute_nil ien, "#{name} is on #101.41; #{SEED_CHANGED}"
      assert_equal name, entry("101.41", ien, ".01").dig(".01", :external)
    end
    assert_nil RpmsRpc::Order.dialog_ien("NO SUCH DIALOG")
  end

  def test_iv_quick_orders_follow_their_display_group
    groups = listed("100.98", ".01;3").to_h { |g| [ g[:ien].to_s, g[:pieces][1] ] }
    dialogs = listed("101.41", ".01;4;5")
    quick_orders = dialogs.select { |d| d[:pieces][1] == "Q" }.uniq { |d| d[:pieces][2] }
    assert_includes quick_orders.map { |q| groups[q[:pieces][2]] }, "IV RX", "an IV RX quick order on #101.41; #{SEED_CHANGED}"
    quick_orders.each do |quick|
      iv = groups[quick[:pieces][2]] == "IV RX"
      assert_equal iv, RpmsRpc::Order.iv_quick_order?(quick[:ien]), "#{quick[:pieces][0]}, display group #{groups[quick[:pieces][2]]}"
    end
    [ "PSJ OR PAT OE", "PSJI OR PAT FLUID OE", "PSO OERR" ].each do |name|
      refute RpmsRpc::Order.iv_quick_order?(RpmsRpc::Order.dialog_ien(name)), "#{name} is a dialog (TYPE D), no quick order"
    end
    refute RpmsRpc::Order.iv_quick_order?(999_999)
  end

  def test_each_schedule_offered_is_on_file
    on_file = listed("51.1", ".01").map { |e| e[:pieces][0] }
    schedules = RpmsRpc::Medication.schedules(DFN)
    refute_empty schedules, SEED_CHANGED
    schedules.each do |schedule|
      assert_includes on_file, schedule[:name]
      refute_empty schedule[:expansion].to_s, "#{schedule[:name]} has an expansion"
    end
  end
end
