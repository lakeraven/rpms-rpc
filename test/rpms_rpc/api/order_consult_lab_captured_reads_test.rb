# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/consult"
require "rpms_rpc/api/lab"
require "rpms_rpc/api/order"
require_relative "../captured_replies"

# The Orders, Consults and Labs tabs' reads, on the replies the demo image sent
# as the provider (test/fixtures/captured_replies/order-consult-lab-reads.yml,
# recorded as flows), replayed through CiaClient's own reads. The round trips
# are test/live/order_visit_posting_reads_live_test.rb,
# consult_reminder_reads_live_test.rb and lab_vital_medication_reads_live_test.rb.
class OrderConsultLabCapturedReadsTest < Minitest::Test
  SLUG = "order-consult-lab-reads"

  def teardown
    RpmsRpc.reset!
  end

  def replay(flow)
    @client = CapturedReplies::ReplayCiaClient.new(CapturedReplies.flow_script(SLUG, flow))
    RpmsRpc.configure { |cfg| cfg.client = @client }
    result = yield
    sent = @client.calls.reject { |c| c[:rpc] == :create_context }.map { |c| [ c[:rpc], c[:params] ] }
    assert_equal CapturedReplies.flow_calls(SLUG, flow), sent, "#{flow}: what the gem sent"
    result
  end

  def test_a_delayed_event_under_its_count_line
    assert_equal [ { event_ien: 1, text: "Delayed Demo Discharge" } ], replay("delayed_events") { RpmsRpc::Order.delayed_events(4) }
  end

  def test_order_summaries_carry_each_orders_fields_and_text
    orders = replay("order_summaries") { RpmsRpc::Order.summaries(4, [ 1, 2 ]) }

    assert_equal [ [ "1;1", 13, 11, "2", 206, "PROFILE,MD", "DEMO IHS CLINIC", 3 ], [ "2;1", 13, 10, "2", 206, "PROFILE,MD", nil, nil ] ],
                 orders.map { |o| o.values_at(:order_id, :display_group_ien, :status_ien, :signature_status, :provider_duz, :provider, :location, :location_ien) }
    assert_equal Time.new(2026, 11, 29, 23, 19), orders.first[:ordered_at]
    assert_equal [ [ ">> Ambulate in hallway twice daily as tolerated. (rpms-ops demo seed order, synthetic) *UNSIGNED*" ],
                   [ ">> Up to chair three times daily after discharge. (rpms-ops demo seed delayed order, synthetic) *UNSIGNED*" ] ],
                 orders.map { |o| o[:text] }
  end

  # summaries lists the patient's orders first (ORWORR AGET) and sends
  # ORWORR GET4LST only when every id is on that list (rpms-rpc#919).
  def test_summaries_answer_only_the_requested_patients_orders
    assert_nil replay("order_not_on_file") { RpmsRpc::Order.summaries(4, [ 999_999_999 ]) }
    assert_nil replay("order_summaries_another_patients") { RpmsRpc::Order.summaries(99_902, [ 1 ]) }
  end

  def test_clinical_indications_are_the_patients_coded_problems
    indications = replay("clinical_indications") { RpmsRpc::Order.clinical_indications(4) }

    assert_equal [ [ "Type 2 diabetes mellitus |", "E11.9", 4, "44054006" ], [ "Acute bronchitis |", "J20.9", 3, "10509002" ],
                   [ "Acute urinary tract infection |", "N39.0", 5, "431309003" ], [ "Coronary atherosclerosis |", "I25.10", 6, "443502000" ] ],
                 indications.map { |i| i.values_at(:name, :icd, :problem_ien, :snomed) }
    assert_equal [ :problem_list ], indications.map { |i| i[:source] }.uniq
  end

  def test_a_patients_consult_and_whether_it_may_be_resubmitted
    assert_equal [ { ien: 1, requested_at: Time.new(2026, 11, 29, 23, 19, 19), status: "p", service: "CARDIOLOGY", kind: "Consult",
                     significant_findings: false, title: "CARDIOLOGY Cons", order_ien: 3, type: :consult } ],
                 replay("consult_list") { RpmsRpc::Consult.for_patient(99_902) }

    assert_equal({ resubmittable: true, reason: nil }, replay("consult_resubmittable") { RpmsRpc::Consult.resubmittable(1) })
  end

  def test_the_newest_and_oldest_lab_result
    assert_equal({ newest: Time.new(2026, 11, 10, 8, 15), oldest: Time.new(2026, 10, 20, 8, 30) },
                 replay("lab_result_range") { RpmsRpc::Lab.result_date_range(990_015) })
  end
end
