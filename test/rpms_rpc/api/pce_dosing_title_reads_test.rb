# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/encounter"
require "rpms_rpc/api/medication"
require "rpms_rpc/api/order"
require "rpms_rpc/api/progress_note"
require_relative "../captured_replies"

# The encounter, dosing, order and note-title reads VueCentric makes around a
# visit, a prescription and a note, on the replies the demo image sent as the
# provider (test/fixtures/captured_replies/pce-dosing-title-reads.yml,
# recorded as flows), replayed through CiaClient's own reads. The round trip
# is test/live/pce_dosing_title_reads_live_test.rb.
class PceDosingTitleReadsTest < Minitest::Test
  SLUG = "pce-dosing-title-reads"
  DOSE = [ { units: "1", schedule: "Q2H" } ].freeze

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

  def test_each_item_answers_whether_it_maps_to_a_cpt
    got = replay("cpt_mappings") { RpmsRpc::Encounter.cpt_mappings([ "5849;AUTTEDT(", "188;AUTTHF(" ]) }
    assert_equal({ "5849;AUTTEDT(" => false, "188;AUTTHF(" => false }, got)
  end

  def test_a_fields_set_of_codes
    codes = [ %w[1 Poor], %w[2 Fair], %w[3 Good], [ "4", "Group-no assessment" ], %w[5 Refused] ].map { |c, t| { code: c, text: t } }
    assert_equal codes, replay("field_codes") { RpmsRpc::Encounter.field_codes("9000010.16", ".06") }
    assert_equal [ { code: "@", text: "(None selected)" } ] + codes,
                 replay("field_codes_with_none") { RpmsRpc::Encounter.field_codes("9000010.16", ".06", with_none: true) }
    assert_empty replay("no_field_codes") { RpmsRpc::Encounter.field_codes("9000010.16", ".01") }
  end

  def test_days_supply_and_quantity_for_the_doses
    assert_equal 30, replay("default_days_supply") { RpmsRpc::Medication.default_days_supply(99_902, drug_ien: 32, orderable_ien: 1521, doses: DOSE) }
    assert_equal 360, replay("quantity_for_days") { RpmsRpc::Medication.quantity_for_days(99_902, drug_ien: 32, days_supply: 30, doses: DOSE) }
    assert_nil replay("quantity_no_frequency") {
      RpmsRpc::Medication.quantity_for_days(99_902, drug_ien: 32, days_supply: 30, doses: [ { units: "1", schedule: "BID" } ])
    }
  end

  # The patient's own order is checked; another patient's order sends only
  # the patient's order list and answers nil.
  def test_a_controlled_substance_check_reads_only_the_patients_order
    refute replay("controlled_substance") { RpmsRpc::Order.controlled_substance?(99_902, 4) }
    assert_nil replay("controlled_substance_other_patient") { RpmsRpc::Order.controlled_substance?(99_902, 1) }
    assert_equal [ "ORWORR AGET" ], CapturedReplies.flow_calls(SLUG, "controlled_substance_other_patient").map(&:first)
  end

  def test_personal_titles_and_document_parameters
    assert_equal({ titles: [], default: nil }, replay("personal_titles") { RpmsRpc::ProgressNote.personal_titles(user_duz: 206) })

    inherited = replay("document_parameters_inherited") { RpmsRpc::ProgressNote.document_parameters(17) }
    assert_equal 3, inherited[:defined_on], "ADVERSE REACTION/ALLERGY takes PROGRESS NOTES' parameters"
    assert_equal [ false, :upload_only, true, true ], inherited.values_at(:require_release, :require_mas_verification, :require_author_to_sign, :multiple_per_visit)
    assert_equal [ 471 ], inherited[:cosignature_user_classes]
    assert_equal :after_author_signs, inherited[:cosignature_alert]

    own = replay("document_parameters_own") { RpmsRpc::ProgressNote.document_parameters(244) }
    assert_equal [ 244, true, false, [] ], own.values_at(:defined_on, :require_release, :multiple_per_visit, :cosignature_user_classes)
    assert_nil replay("document_parameters_missing") { RpmsRpc::ProgressNote.document_parameters(999_999) }
  end

  # A reply that is not the routine's raises rather than reading as an
  # answer: each flow's own replies, with the read's reply replaced.
  def test_a_reply_that_is_not_the_routines_raises
    {
      [ "cpt_mappings", "ORWPCE HASCPT", "5\x00188;AUTTHF(=0\r5849;AUTTEDT(=0\r" ] => -> { RpmsRpc::Encounter.cpt_mappings([ "5849;AUTTEDT(", "188;AUTTHF(" ]) },
      [ "default_days_supply", "ORWDPS1 DFLTSPLY", "5\x0030 DAYS" ] => lambda {
        RpmsRpc::Medication.default_days_supply(99_902, drug_ien: 32, orderable_ien: 1521, doses: DOSE)
      },
      [ "quantity_for_days", "ORWDPS2 DAY2QTY", "5\x00-1^no quantity" ] => lambda {
        RpmsRpc::Medication.quantity_for_days(99_902, drug_ien: 32, days_supply: 30, doses: DOSE)
      },
      [ "controlled_substance", "ORDEA CSVALUE", "6\x00Y" ] => -> { RpmsRpc::Order.controlled_substance?(99_902, 4) },
      [ "personal_titles", "TIU PERSONAL TITLE LIST", "5\x0017^ADVERSE REACTION/ALLERGY\r" ] => -> { RpmsRpc::ProgressNote.personal_titles(user_duz: 206) },
      [ "document_parameters_own", "TIU GET DOCUMENT PARAMETERS", "5\x00PROGRESS NOTES^1\r" ] => -> { RpmsRpc::ProgressNote.document_parameters(244) }
    }.each do |(flow, rpc, reply), read|
      script = CapturedReplies.flow_script(SLUG, flow).merge(rpc => [ reply.b ])
      RpmsRpc.configure { |cfg| cfg.client = CapturedReplies::ReplayCiaClient.new(script) }
      assert_raises(RpmsRpc::Client::RpcError, "#{rpc} answered #{reply.inspect}") { read.call }
    end
  end

  # Nothing is sent for an argument that cannot be one.
  def test_an_argument_that_is_not_one_sends_nothing
    @client = CapturedReplies::ReplayCiaClient.new({})
    RpmsRpc.configure { |cfg| cfg.client = @client }

    assert_empty RpmsRpc::Encounter.cpt_mappings([])
    assert_raises(ArgumentError) { RpmsRpc::Encounter.cpt_mappings([ "5849^AUTTEDT(" ]) }
    assert_empty RpmsRpc::Encounter.field_codes("FILE", ".06")
    assert_nil RpmsRpc::Medication.default_days_supply(99_902, drug_ien: 32, orderable_ien: 1521, doses: [])
    assert_nil RpmsRpc::Medication.quantity_for_days(99_902, drug_ien: 32, days_supply: 30, doses: [ { units: "1", schedule: "Q2H^X" } ])
    assert_nil RpmsRpc::Medication.quantity_for_days(99_902, drug_ien: "x", days_supply: 30, doses: DOSE)
    assert_nil RpmsRpc::Order.controlled_substance?(99_902, "4;1x")
    assert_nil RpmsRpc::Order.controlled_substance?(0, 4)
    assert_equal({ titles: [], default: nil }, RpmsRpc::ProgressNote.personal_titles(user_duz: "x"))
    assert_nil RpmsRpc::ProgressNote.document_parameters("17x")
    assert_empty @client.calls
  end
end
