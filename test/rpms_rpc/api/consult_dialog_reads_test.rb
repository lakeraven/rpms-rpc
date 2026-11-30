# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/consult"
require_relative "../captured_replies"

# The consult dialog's reads VueCentric makes, on the replies the demo image
# sent as the provider (test/fixtures/captured_replies/consult-dialog-reads.yml,
# recorded as flows), replayed through CiaClient's own reads. The round trip
# is test/live/consult_dialog_reads_live_test.rb.
class ConsultDialogReadsTest < Minitest::Test
  SLUG = "consult-dialog-reads"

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

  # The patient's own request is read as text; another patient's request
  # sends only the patient's request list and answers nil.
  def test_text_reads_only_the_patients_request
    text = replay("text") { RpmsRpc::Consult.fetch_text(99_902, 1) }
    lines = text.split("\n", -1)
    assert_equal "Current Pat. Status:   Outpatient", lines.first
    assert_equal "", lines[1], "a blank line stays where the routine put it"
    assert_includes lines, "To Service:            CARDIOLOGY"
    assert_includes lines, "Status:                PENDING"
    assert_match(/\A=+ END =+\z/, lines.last)

    assert_nil replay("text_other_patient") { RpmsRpc::Consult.fetch_text(990_051, 1) }
    assert_equal [ "ORQQCN LIST" ], CapturedReplies.flow_calls(SLUG, "text_other_patient").map(&:first)
  end

  def test_the_service_tree
    all = replay("services") { RpmsRpc::Consult.services }
    assert_equal({ ien: 1, name: "ALL SERVICES", parent_ien: nil, has_children: true, usage: nil, synonym: false, orderable_ien: 1522 }, all.first)
    assert_equal [ 4, 3, 6, 5, 7 ], all.drop(1).map { |s| s[:ien] }
    assert(all.drop(1).all? { |s| s[:parent_ien] == 1 && !s[:has_children] && s[:orderable_ien] })
    assert_equal "CARDIOLOGY", all[1][:name]

    assert_equal all, replay("services_for_display") { RpmsRpc::Consult.services(purpose: :display, synonyms: false) }
    assert_equal [ { ien: 2, name: "SUICIDE HOTLINE", parent_ien: nil, has_children: false, usage: :tracking_only, synonym: false, orderable_ien: 1514 } ],
                 replay("services_tracking_only") { RpmsRpc::Consult.services(start_ien: 2) }
    assert_empty replay("services_missing") { RpmsRpc::Consult.services(start_ien: 999) }
  end

  def test_the_provisional_diagnosis_prompt
    assert_equal({ prompt: :optional, input: :lexicon }, replay("provisional_prompt_set") { RpmsRpc::Consult.provisional_diagnosis_prompt(3) })
    assert_equal({ prompt: :required, input: :free_text }, replay("provisional_prompt_unset") { RpmsRpc::Consult.provisional_diagnosis_prompt(4) })
    assert_nil replay("provisional_prompt_missing") { RpmsRpc::Consult.provisional_diagnosis_prompt(999) }
  end

  def test_prerequisites_and_unresolved_requests
    assert_nil replay("prerequisites_none") { RpmsRpc::Consult.prerequisites(99_902, 4) }
    assert_equal({ completable: false, show_consults: true }, replay("unresolved") { RpmsRpc::Consult.unresolved(99_902) })
    assert_equal({ completable: false, show_consults: true }, replay("unresolved_no_requests") { RpmsRpc::Consult.unresolved(990_051) })
  end

  # A reply that is not the routine's raises rather than reading as an
  # answer: each flow's own replies, with the read's reply replaced.
  def test_a_reply_that_is_not_the_routines_raises
    {
      [ "services", "ORQQCN SVC W/SYNONYMS", "5\x00-1^Unexpected error\r" ] => -> { RpmsRpc::Consult.services },
      [ "services", "ORQQCN SVC W/SYNONYMS", "5\x004^CARDIOLOGY^1^^7^1516\r" ] => -> { RpmsRpc::Consult.services },
      [ "provisional_prompt_set", "ORQQCN PROVDX", "5\x00O" ] => -> { RpmsRpc::Consult.provisional_diagnosis_prompt(3) },
      [ "provisional_prompt_set", "ORQQCN PROVDX", "5\x00X^L" ] => -> { RpmsRpc::Consult.provisional_diagnosis_prompt(3) },
      [ "unresolved", "ORQQCN UNRESOLVED", "5\x000" ] => -> { RpmsRpc::Consult.unresolved(99_902) },
      [ "unresolved", "ORQQCN UNRESOLVED", "5\x002^1" ] => -> { RpmsRpc::Consult.unresolved(99_902) }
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

    assert_nil RpmsRpc::Consult.fetch_text(99_902, "1x")
    assert_nil RpmsRpc::Consult.fetch_text(0, 1)
    assert_empty RpmsRpc::Consult.services(start_ien: "CARDIOLOGY")
    assert_empty RpmsRpc::Consult.services(purpose: :forwarding)
    assert_nil RpmsRpc::Consult.provisional_diagnosis_prompt("3;99PRC")
    assert_nil RpmsRpc::Consult.prerequisites(99_902, "")
    assert_nil RpmsRpc::Consult.prerequisites("", 4)
    assert_nil RpmsRpc::Consult.unresolved("")
    assert_empty @client.calls
  end
end
