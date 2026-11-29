# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/allergy"
require "rpms_rpc/api/lab"
require "rpms_rpc/api/medication"
require "rpms_rpc/api/patient"
require "rpms_rpc/api/patient_goal"
require "rpms_rpc/api/vital"
require_relative "../captured_replies"

# The Cover Sheet's VueCentric-only reads on the replies the demo image sent
# as the provider (test/fixtures/captured_replies/cover-sheet-reads.yml,
# recorded as flows), replayed through CiaClient's own reads. The round trips
# are test/live/lab_vital_medication_reads_live_test.rb,
# order_visit_posting_reads_live_test.rb, clinical_context_reads_live_test.rb
# and patient_goal_live_test.rb.
class CoverSheetReadsTest < Minitest::Test
  SLUG = "cover-sheet-reads"

  def teardown
    RpmsRpc.reset!
  end

  def replay(flow)
    @flow = flow
    @client = CapturedReplies::ReplayCiaClient.new(CapturedReplies.flow_script(SLUG, flow))
    RpmsRpc.configure { |cfg| cfg.client = @client }
    result = yield
    sent = @client.calls.reject { |c| c[:rpc] == :create_context }.map { |c| [ c[:rpc], c[:params] ] }
    assert_equal CapturedReplies.flow_calls(SLUG, flow), sent, "#{flow}: what the gem sent"
    result
  end

  def test_the_latest_vital_of_each_type
    latest = replay("vitals_latest") { RpmsRpc::Vital.latest_by_type(99_902) }

    assert_equal %w[PU BP HT WT], latest.map { |r| r[:abbreviation] }
    assert_equal({ measurement_ien: 3, name: "HEIGHT", abbreviation: "HT", taken_at: Time.new(2026, 8, 25, 9, 0),
                   value: "70 in", alternate_value: "177.8 cm", qualifiers: nil }, latest[2])
    assert_equal "142/88 mmHg", latest[1][:value]
  end

  def test_the_vitals_grid_lists_the_types_then_the_results
    grid = replay("vitals_grid") { RpmsRpc::Vital.grid(99_902) }

    assert_equal 22, grid[:vitals].size
    assert_equal({ control_ien: 4, type_ien: 4, name: "BLOOD PRESSURE", abbreviation: "BP", units: "mmHg", low: "90",
                   high: "150", percentile_rpc: nil, has_qualifiers: true }, grid[:vitals][3])
    assert_equal "BEHOVM PCTILE", grid[:vitals].find { |v| v[:abbreviation] == "HT" }[:percentile_rpc]
    assert_equal [ [ "PU", "82", 4 ], [ "BP", "142/88", 1 ], [ "HT", "70", 3 ], [ "WT", "214", 2 ] ],
                 grid[:results].map { |r| r.values_at(:abbreviation, :value, :measurement_ien) }
    assert_equal [ Time.new(2026, 8, 25, 9, 0) ], grid[:results].map { |r| r[:taken_at] }.uniq
  end

  def test_the_medication_profile_reads_a_pending_order_and_an_active_prescription
    pending, active = replay("medication_profile") { RpmsRpc::Medication.profile(99_902) }

    assert_equal [ "2P;O", "OP", "ASPIRIN", "PENDING", 5, nil ], pending.values_at(:order_id, :type, :name, :status, :order_ien, :prescription_number)
    assert_equal [ "ASPIRIN  Qty: 30", "Sig: TAKE 1 TABLET BY MOUTH EVERY DAY" ], pending[:instructions]
    assert_equal [ "1R;O", "ACTIVE", 4, "X100250", "68788-4097-08", "30", "30", "3" ],
                 active.values_at(:order_id, :status, :order_ien, :prescription_number, :ndc, :days_supply, :quantity, :refills_remaining)
    assert_equal [ Date.new(2026, 11, 29), Date.new(2027, 11, 29) ], active.values_at(:start_date, :stop_date)
    assert_equal "ASPIRIN  Qty: 30 for 30 days", active[:instructions].first
  end

  def test_the_lab_cover_sheet_lists_the_patients_order
    orders = replay("lab_orders") { RpmsRpc::Lab.cover_sheet_orders(99_902) }

    assert_equal [ { order_id: "6;1", text: "POC GLUCOSE BLOOD WC LB #1", start_at: Time.new(2026, 11, 29, 21, 30, 7), status: "COMPLETE" } ], orders
  end

  def test_postings_name_the_allergies_the_clinical_warning_and_a_record_flag
    warning = replay("postings_warning") { RpmsRpc::Patient.postings(4) }
    assert_equal [ { kind: :allergies, ien: nil, title: "ALLERGIES", modifier: "Known allergies", date: nil },
                   { kind: :clinical_warning, ien: 1, title: "CLINICAL WARNING", modifier: nil, date: Time.new(2026, 8, 28, 1, 26) } ], warning

    flag = replay("postings_flag") { RpmsRpc::Patient.postings(990_003) }
    assert_equal [ { kind: :record_flag, ien: 1, title: "BEHAVIORAL", modifier: "BEHAVIORAL", date: Time.new(2026, 11, 29, 21, 30, 13) } ], flag
  end

  def test_the_allergy_entry_the_provider_may_verify
    entries = replay("allergies_to_sign") { RpmsRpc::Allergy.awaiting_signature(99_902) }

    assert_equal [ { ien: 1, action: :verify, reactant: "PENICILLIN" } ], entries
  end

  def test_a_goal_reads_with_its_types_and_review
    goals = replay("goals") { RpmsRpc::PatientGoal.for_patient("990044") }

    assert_equal 1, goals.size
    goal = goals.first
    assert_equal [ 1, 1, "GOAL SET", "A", "ACTIVE", "DEMO IHS CLINIC", "PROFILE,MD" ],
                 goal.values_at(:ien, :goal_number, :setting, :status, :status_name, :facility, :provider)
    assert_equal [ Date.new(2026, 11, 16), Date.new(2026, 12, 16) ], goal.values_at(:start_date, :follow_up_date)
    assert_equal [ [ "PHYSICAL ACTIVITY", "NUTRITION" ], "Walk 30 minutes a day", "Blood sugar control" ], goal.values_at(:types, :name, :reason)
    assert_equal [ { date: Date.new(2026, 11, 20), note: "Walked three days this week" } ], goal[:reviews]
  end
end
