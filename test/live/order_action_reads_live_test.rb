# frozen_string_literal: true

require_relative "live_helper"
require_relative "wire_reads"
require "rpms_rpc/api/order"
require "rpms_rpc/api/medication"

# The order action reads VueCentric makes, as the provider (rpms-rpc#957),
# each checked against the file it reads or another read of the same record:
#
# - Order.action_validity (ORWDXA VALID): the patient's active order may be
#   discontinued, and may not be released from a hold it is not on (#100
#   node 3 STATUS is not ON HOLD); nil for another patient's order.
# - Order.signature_required? (ORWD1 SIG4ONE): each of the patient's orders,
#   its SIGNATURE REQUIRED (#100 field 14) as filed, and nil for another
#   patient's order.
# - Order.requesting_physician_cancelled_reason_ien (ORWDXA DCREQIEN): the
#   one ORDER REASON (#100.03) whose SYNONYM (.03) is REQ.
# - Medication.drug_message (ORWDPS32 DRUGMSG): each DRUG (#50) on file, its
#   MESSAGE (101) and SPECIAL HANDLING (205) as filed.
#
# Reads only.
class OrderActionReadsLiveTest < LiveSpec::Test
  include WireReads

  runs_as :provider

  DFN = 99_902 # DEMO,PATIENT TWO, with the seeded prescription
  ORDER = 4 # her seeded prescription
  SEED_CHANGED = "the seed may have changed: is this the demo image?"

  def other_patients_order
    listed("100", ".02").find { |o| o[:pieces][0] != "#{DFN};DPT(" } || flunk("an order of another patient; #{SEED_CHANGED}")
  end

  def test_an_action_on_the_patients_order_is_judged_and_another_patients_is_not
    assert_equal({ valid: true, reason: nil }, RpmsRpc::Order.action_validity(DFN, ORDER, :discontinue), SEED_CHANGED)
    refute_equal "ON HOLD", entry("100", ORDER, "5").dig("5", :external)
    refused = RpmsRpc::Order.action_validity(DFN, ORDER, :release_hold)
    assert_equal({ valid: false, reason: "Orders not on hold cannot be released!" }, refused)
    other = other_patients_order
    assert_nil RpmsRpc::Order.action_validity(DFN, other[:ien], :discontinue), "order #{other[:ien]} is #{other[:pieces][0]}'s"
  end

  def test_whether_an_order_requires_a_signature_is_the_order_as_filed
    orders = RpmsRpc::Order.list(DFN, filter: :all).filter_map { |row| row[:ien] }.uniq
    refute_empty orders, SEED_CHANGED
    orders.each do |ien|
      # SIG4ONE^ORWD1 reads ^OR(100,IFN,0) piece 16: SIGNATURE REQUIRED, 0 NONE, 1 ORELSE, 2 ORES.
      filed = entry("100", ien, "14").dig("14", :internal).to_i.positive?
      assert_equal filed, RpmsRpc::Order.signature_required?(DFN, ien), "order #{ien}"
    end
    other = other_patients_order
    assert_nil RpmsRpc::Order.signature_required?(DFN, other[:ien]), "order #{other[:ien]} is #{other[:pieces][0]}'s"
  end

  def test_the_requesting_physician_cancelled_reason_is_the_one_with_synonym_req
    req = listed("100.03", ".03").select { |r| r[:pieces][0] == "REQ" }
    assert_equal 1, req.size, "one ORDER REASON has synonym REQ: #{req.inspect}"
    assert_equal req.first[:ien].to_i, RpmsRpc::Order.requesting_physician_cancelled_reason_ien
  end

  def test_each_drugs_messages_are_as_filed
    drugs = listed("50", ".01;101;205")
    refute_empty drugs, SEED_CHANGED
    drugs.each do |drug|
      filed = drug[:pieces].values_at(1, 2).map { |v| v.to_s.strip.empty? ? nil : v.strip }
      assert_equal filed, RpmsRpc::Medication.drug_message(drug[:ien]).values_at(:message, :special_handling), "drug #{drug[:ien]}"
    end
  end
end
