# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/patient"
require_relative "../captured_replies"

# Patient.open: RPMS's sensitive-record check, and its access log once the
# user chooses to go on, the way VueCentric opens a patient. Each test replays
# what the gem sent as the provider test role (no DG SENSITIVITY key) on the
# demo build, where TANGO,MARLOWE (990020) is a sensitive record and DEMO,PATIENT
# TWO (99902) is not (test/fixtures/captured_replies/patient-open.yml).
class PatientOpenTest < Minitest::Test
  SLUG = "patient-open"
  ACCESS = "DG SENSITIVE RECORD ACCESS"
  BULLETIN = "DG SENSITIVE RECORD BULLETIN"

  def teardown
    RpmsRpc.reset!
  end

  def replay(script)
    @client = CapturedReplies::ReplayCiaClient.new(script)
    RpmsRpc.configure { |cfg| cfg.client = @client }
  end

  def replay_flow(flow) = replay(CapturedReplies.flow_script(SLUG, flow))

  def sent = @client.calls.reject { |c| c[:rpc] == :create_context }.map { |c| [ c[:rpc], c[:params] ] }
  def contexts = @client.calls.select { |c| c[:rpc] == :create_context }.map { |c| c[:params].first }

  def test_a_record_that_is_not_sensitive_opens_with_the_dfn_alone_sent
    replay_flow("not_sensitive")

    opening = RpmsRpc::Patient.open(99_902)

    assert_equal RpmsRpc::Patient::Opening.new(status: :open, code: 0, messages: []), opening
    assert_predicate opening, :open?
    assert_equal [ [ ACCESS, [ "99902" ] ] ], sent
    assert_equal CapturedReplies.flow_calls(SLUG, "not_sensitive"), sent
    assert_equal [ "OR CPRS GUI CHART", "CIAV VUECENTRIC" ], contexts, "the check runs under OR CPRS GUI CHART, then the session's option is restored"
  end

  def test_a_sensitive_record_answers_rpms_warning_and_sends_no_bulletin
    replay_flow("sensitive")

    opening = RpmsRpc::Patient.open(990_020)

    assert_predicate opening, :needs_acknowledgment?
    refute_predicate opening, :open?
    assert_equal 2, opening.code
    assert_equal [ "***WARNING***", "***RESTRICTED RECORD***" ], opening.messages.first(2)
    assert_includes opening.messages.join(" "), "Privacy Act of 1974"
    assert_equal [ [ ACCESS, [ "990020" ] ] ], sent
  end

  def test_acknowledging_a_sensitive_record_checks_again_then_sends_the_bulletin
    replay_flow("acknowledged")

    opening = RpmsRpc::Patient.open(990_020, acknowledge: true)

    assert_predicate opening, :open?
    assert_equal 2, opening.code, "the code is still the check's"
    assert_equal "***WARNING***", opening.messages.first
    assert_equal [ [ ACCESS, [ "990020" ] ], [ BULLETIN, [ "990020" ] ] ], sent
    assert_equal CapturedReplies.flow_calls(SLUG, "acknowledged"), sent
    assert_equal [ "OR CPRS GUI CHART", "CIAV VUECENTRIC" ], contexts, "one bind for both calls"
  end

  # The script holds no bulletin reply, so a bulletin sent here would fail the test.
  def test_acknowledging_a_record_that_is_not_sensitive_sends_no_bulletin
    replay_flow("not_sensitive")

    assert_predicate RpmsRpc::Patient.open(99_902, acknowledge: true), :open?
    assert_equal [ [ ACCESS, [ "99902" ] ] ], sent
  end

  # PTSEC^DGSEC4's -1 (here its reply to a missing DFN) is no decision: nothing opens.
  def test_a_check_that_answers_no_documented_code_raises
    replay(ACCESS => [ CapturedReplies.raw("dg-sensitive", "access_no_dfn") ])

    error = assert_raises(RpmsRpc::Client::RpcError) { RpmsRpc::Patient.open(990_020) }
    assert_match(/DG SENSITIVE RECORD ACCESS answered no documented code/, error.message)
  end

  # NOTICE^DGSEC4's 0 (here its reply to a missing DFN) filed nothing: the acknowledged open raises.
  def test_an_acknowledged_open_raises_when_the_bulletin_is_not_filed
    replay(ACCESS => [ CapturedReplies.raw(SLUG, "acknowledged/1") ],
           BULLETIN => [ CapturedReplies.raw("dg-sensitive", "bulletin_no_dfn") ])

    error = assert_raises(RpmsRpc::Client::RpcError) { RpmsRpc::Patient.open(990_020, acknowledge: true) }
    assert_match(/DG SENSITIVE RECORD BULLETIN did not record the access/, error.message)
  end

  def test_a_dfn_that_is_not_a_positive_integer_raises_and_sends_nothing
    replay({})

    [ nil, "", "0", 0, -1, "0990020", "990020x" ].each do |dfn|
      assert_raises(ArgumentError, "dfn #{dfn.inspect}") { RpmsRpc::Patient.open(dfn) }
    end
    assert_empty @client.calls
  end

  def test_open_is_a_non_idempotent_write_in_retry_safety
    assert_equal :non_idempotent_write, RpmsRpc::RetrySafety.for(RpmsRpc::Patient, :open)
  end
end
