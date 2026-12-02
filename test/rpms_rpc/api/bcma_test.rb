# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/bcma"
require_relative "../captured_replies"

# Bcma.med_administrations on the replies the demo image sent as the nurse
# (test/fixtures/captured_replies/psb-coversheet1.yml, recorded as flows),
# replayed through CiaClient's own reads. The round trip, with the dose given
# through BCMA in its setup, is test/live/med_administration_live_test.rb; the
# refusal of other roles is test/live/role_refusal_live_test.rb.
class BcmaTest < Minitest::Test
  SLUG = "psb-coversheet1"
  PATIENT = 990_016 # PAPA,BLAIR
  NURSE_DUZ = 205   # PROFILE,RN on the demo image

  def teardown
    RpmsRpc.reset!
  end

  def replay(flow)
    @client = CapturedReplies::ReplayCiaClient.new(flow ? CapturedReplies.flow_script(SLUG, flow) : {})
    RpmsRpc.configure { |cfg| cfg.client = @client }
  end

  def sent = @client.calls.reject { |c| c[:rpc] == :create_context }.map { |c| [ c[:rpc], c[:params] ] }

  def test_a_dose_given_through_bcma_reads_back_against_its_order_with_nurse_time_and_status
    replay("given")

    given = RpmsRpc::Bcma.med_administrations(dfn: PATIENT)

    assert_equal CapturedReplies.flow_calls(SLUG, "given"), sent
    assert_equal [ [ "PSB COVERSHEET1", [ PATIENT.to_s, "72" ] ] ], sent, "the DFN and the widest window the client offers"
    assert_includes @client.calls, { rpc: :create_context, params: [ "PSB GUI CONTEXT - USER" ] }, "bound BCMA's context"
    assert_equal 1, given.size, "one dose given; the order's next scheduled slot is no administration"
    dose = given.first
    assert_kind_of RpmsRpc::Bcma::Administration, dose
    assert_equal "1U", dose.order_ien
    assert_equal "ASPIRIN TAB,SA", dose.medication
    assert_equal :given, dose.status
    assert_equal "G", dose.status_code
    assert_equal NURSE_DUZ, dose.nurse_duz
    assert_equal "RN", dose.nurse_initials
    assert_kind_of Integer, dose.ien
    assert_kind_of Time, dose.action_at
    assert_nil dose.bag_id
    assert_nil dose.prn_reason
    assert_predicate dose, :frozen?
  end

  def test_the_order_filter_keeps_that_orders_doses_only
    replay("given")
    assert_equal [ "1U" ], RpmsRpc::Bcma.med_administrations(dfn: PATIENT, order_ien: "1u").map(&:order_ien)

    replay("given")
    assert_empty RpmsRpc::Bcma.med_administrations(dfn: PATIENT, order_ien: "2U"), "an order the patient has no dose on"
  end

  def test_a_patient_with_no_bcma_orders_has_no_administrations
    replay("no_orders")

    assert_empty RpmsRpc::Bcma.med_administrations(dfn: 99_902)
    assert_equal CapturedReplies.flow_calls(SLUG, "no_orders"), sent
  end

  # The cover sheet names each order's patient (ORD ^2). A reply naming
  # another patient is not this patient's list: it raises, and nothing of it
  # is returned.
  def test_a_reply_naming_another_patient_raises
    replay("given")

    error = assert_raises(RpmsRpc::Client::RpcError) { RpmsRpc::Bcma.med_administrations(dfn: 99_902) }

    assert_match(/another patient/, error.message)
    refute_match(/990016|PAPA|ASPIRIN/, error.message, "names nothing of the other patient's record")
  end

  # The replay client has no reply for any RPC, so a call would fail the test.
  def test_an_id_that_is_not_one_sends_nothing
    replay(nil)
    [ [ nil, nil ], [ 0, nil ], [ "990016;1", nil ], [ "", nil ], [ PATIENT, "1" ], [ PATIENT, "U1" ], [ PATIENT, 1 ] ].each do |dfn, order|
      assert_raises(ArgumentError, "med_administrations(dfn: #{dfn.inspect}, order_ien: #{order.inspect})") do
        RpmsRpc::Bcma.med_administrations(dfn: dfn, order_ien: order)
      end
    end
    assert_empty @client.calls
  end
end
