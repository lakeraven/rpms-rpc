# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/behavioral_health"
require "rpms_rpc/api/behavioral_health/encounters"
require_relative "../captured_replies"
require_relative "behavioral_health/amhg_replay"

# The behavioral health print displays, on the replies the demo image sent as
# the BH provider (test/fixtures/captured_replies/bh-print-displays.yml,
# recorded as flows), replayed through CiaClient's own reads. The round trip
# is test/live/bh_print_displays_live_test.rb.
class BhPrintDisplaysTest < Minitest::Test
  SLUG = "bh-print-displays"
  BH = RpmsRpc::BehavioralHealth::Encounters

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

  # Each record display reads only the patient's own record: another
  # patient's sends only the patient's own list and answers nil.
  def test_a_record_display_reads_only_the_patients_record
    { "pcc_problem_display_other_patient" => [ -> { BH.pcc_problem_display(4, 47) }, "AMHG GET PCC PROBLEM LIST" ],
      "encounter_form_other_patient" => [ -> { BH.encounter_form(4, 1) }, "AMHG GET VISITS" ],
      "suicide_form_display_other_patient" => [ -> { BH.suicide_form_display(4, 1) }, "AMHG GET SUICIDE FORMS" ] }.each do |flow, (read, list)|
      assert_nil replay(flow) { read.call }, flow
      assert_equal [ list ], CapturedReplies.flow_calls(SLUG, flow).map(&:first), flow
    end
  end

  def test_the_pcc_problem_display
    lines = replay("pcc_problem_display") { BH.pcc_problem_display(990_017, 47) }
    assert_match(/\ADIAGNOSIS: F32\.9 +PATIENT NAME: QUEBEC,SAGE\z/, lines.first)
    assert_includes lines, "  PROVIDER NARRATIVE: *MAJOR DEPRESSIVE DISORDER SINGLE EPISODE"
  end

  def test_the_encounter_form_and_the_suicide_form_display
    form = replay("encounter_form") { BH.encounter_form(990_017, 1) }
    assert(form.any? { |l| l.include?("PCC BEHAVIORAL HEALTH ENCOUNTER RECORD") }, "the encounter form's heading")
    assert(form.any? { |l| l.include?("QUEBEC,SAGE") }, "the record's patient")

    suicide = replay("suicide_form_display") { BH.suicide_form_display(990_017, 1) }
    refute_match(/\A\d+\z/, suicide.first.to_s, "the count node is dropped")
    assert(suicide.any? { |l| l.include?("Suicide Reporting Form") }, "the form's heading")
    assert(suicide.any? { |l| l.match?(/Case #: \d+0000990017\b/) }, "the case number ends in the patient's DFN")
  end

  def test_the_health_summary_and_the_face_sheet
    summary = replay("health_summary") { BH.health_summary(990_017, type: "ADULT REGULAR") }
    assert(summary.any? { |l| l.include?("QUEBEC,SAGE #990017") && l.include?("(ADULT REGULAR SUMMARY)") }, "the summary's heading")

    sheet = replay("face_sheet") { BH.face_sheet(990_017) }
    assert(sheet.any? { |l| l.start_with?("PATIENT: QUEBEC,SAGE") && l.include?("CHART #: 990017") }, "the face sheet's patient line")
  end

  # A bound display's check and read run in one AMHGRPC scope, one bind and
  # one restore of the caller's option.
  def test_each_bound_display_runs_under_amhgrpc_and_restores_the_callers_context
    signon = AmhgReplay::Client::SIGNON_CONTEXT
    { "pcc_problem_display" => -> { BH.pcc_problem_display(990_017, 47) },
      "encounter_form" => -> { BH.encounter_form(990_017, 1) },
      "suicide_form_display" => -> { BH.suicide_form_display(990_017, 1) } }.each do |flow, read|
      client = AmhgReplay.flow(SLUG, flow)
      read.call
      calls = client.calls.reject { |c| c[:rpc] == :create_context }
      assert_equal CapturedReplies.flow_calls(SLUG, flow), calls.map { |c| [ c[:rpc], c[:params] ] }, flow
      calls.each { |call| assert_equal "AMHGRPC", call[:context], "#{flow}: #{call[:rpc]}" }
      assert_equal signon, client.current_context, "#{flow} left the session on #{client.current_context.inspect}"
      assert_equal [ "AMHGRPC", signon ], client.binds, "#{flow} context binds"
    end
  end

  # Nothing is sent for an argument that cannot be one.
  def test_an_argument_that_is_not_one_sends_nothing
    @client = CapturedReplies::ReplayCiaClient.new({})
    RpmsRpc.configure { |cfg| cfg.client = @client }

    assert_nil BH.encounter_form(990_017, 1, form: "X")
    assert_nil BH.encounter_form(990_017, "1x")
    assert_nil BH.suicide_form_display(0, 1)
    assert_nil BH.pcc_problem_display(990_017, "")
    assert_empty BH.health_summary(990_017, type: " ")
    assert_empty BH.health_summary(990_017, type: "A|B")
    assert_empty BH.face_sheet("4;1")
    assert_empty @client.calls
  end
end
