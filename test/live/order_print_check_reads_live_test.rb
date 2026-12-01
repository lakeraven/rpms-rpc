# frozen_string_literal: true

require_relative "live_helper"
require_relative "wire_reads"
require "rpms_rpc/api/order"

# The signing dialog's print and order check reads VueCentric makes, as the
# provider (rpms-rpc#957), each checked against the file it reads or the
# routine's own rule:
#
# - Order.copies_to_print (ORWD2 DEVINFO): the seeded prescription released
#   prints its service copy and signed does not; a copy is asked for (its
#   prompt is not :none) exactly when some order prints it; nil for another
#   patient's order.
# - Order.display_checks (ORWDXC DISPLAY): the PSO dialog warns of renal
#   results for the patient over 65 (#2 AGE) and not for the prescription's
#   patient, who is younger.
# - Order.session_checks (ORWDXC SESSION): each unreleased or delayed order
#   (#100 STATUS 11 or 10) answers only checks of its own, a released one
#   none; nil for another patient's order.
#
# Reads only. The patients are found from the orders on file, so the spec
# holds on images whose demo patients have other DFNs.
class OrderPrintCheckReadsLiveTest < LiveSpec::Test
  include WireReads

  runs_as :provider

  ORDER = 4 # the seeded prescription
  CLINIC = 3 # DEMO IHS CLINIC
  OVER_65 = 990_034 # a seeded patient over 65
  SEED_CHANGED = "the seed may have changed: is this the demo image?"
  RENAL = /\APatient >65\. Renal Results/

  def orders_on_file = listed("100", ".02;5")
  def patient_of(order) = order[:pieces][0][/\A(\d+);DPT\(\z/, 1]&.to_i || flunk("order #{order[:ien]}: #{order.inspect}")
  def prescription = orders_on_file.find { |o| o[:ien] == ORDER.to_s } || flunk("order #{ORDER}; #{SEED_CHANGED}")
  def age(dfn) = entry("2", dfn, ".033").dig(".033", :internal).to_i

  def test_what_prints_is_the_routines_rule_for_the_patients_orders
    dfn = patient_of(prescription)
    assert_equal "DEMO IHS CLINIC", entry("44", CLINIC, ".01").dig(".01", :external), SEED_CHANGED
    released = RpmsRpc::Order.copies_to_print(dfn, CLINIC, { "#{ORDER};1" => :released })
    signed = RpmsRpc::Order.copies_to_print(dfn, CLINIC, { "#{ORDER};1" => :signed })
    assert_equal [ true ], released[:orders].select { |o| o[:order_id] == "#{ORDER};1" }.map { |o| o[:service] }
    assert_equal [ false ], signed[:orders].select { |o| o[:order_id] == "#{ORDER};1" }.map { |o| o[:service] }
    [ released, signed ].each do |got|
      RpmsRpc::Order::PRINT_COPIES.each do |copy|
        assert_equal got[:orders].none? { |o| o[copy] }, got[:copies][copy][:prompt] == :none, "#{copy}: #{got.inspect}"
      end
    end
    other = orders_on_file.find { |o| patient_of(o) != dfn } || flunk("an order of another patient; #{SEED_CHANGED}")
    assert_nil RpmsRpc::Order.copies_to_print(dfn, CLINIC, { "#{other[:ien]};1" => :released }), "order #{other[:ien]} is not #{dfn}'s"
  end

  def test_the_pso_dialog_warns_of_renal_results_only_for_the_patient_over_65
    younger = patient_of(prescription)
    assert_operator age(OVER_65), :>, 65, SEED_CHANGED
    assert_operator age(younger), :<=, 65, SEED_CHANGED
    assert(RpmsRpc::Order.display_checks(OVER_65, "PSO").any? { |text| text.match?(RENAL) }, "PSO checks for #{OVER_65}")
    assert(RpmsRpc::Order.display_checks(younger, "PSO").none? { |text| text.match?(RENAL) }, "PSO checks for #{younger}")
  end

  def test_session_checks_name_only_the_unreleased_order_asked_about
    unreleased = orders_on_file.select { |o| %w[10 11].include?(o[:pieces][1]) }
    refute_empty unreleased, "an unreleased or delayed order; #{SEED_CHANGED}"
    unreleased.each do |order|
      got = RpmsRpc::Order.session_checks(patient_of(order), [ order[:ien] ])
      assert_kind_of Array, got, "order #{order[:ien]}"
      assert_empty got.reject { |check| check[:order_id] == "#{order[:ien]};1" }, "order #{order[:ien]}"
    end
    dfn = patient_of(prescription)
    assert_equal [], RpmsRpc::Order.session_checks(dfn, [ ORDER ]), "order #{ORDER} is released (STATUS #{prescription[:pieces][1]})"
    other = unreleased.find { |o| patient_of(o) != dfn } || flunk("an unreleased order of another patient; #{SEED_CHANGED}")
    assert_nil RpmsRpc::Order.session_checks(dfn, [ other[:ien] ]), "order #{other[:ien]} is not #{dfn}'s"
  end
end
