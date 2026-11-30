# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/clinical_review"
require_relative "../captured_replies"

# What ClinicalReview refuses before anything is filed. Filing, reading back
# and refusing another patient's visit are proven live
# (test/live/clinical_review_live_test.rb).
class ClinicalReviewTest < Minitest::Test
  class RecordingClient
    attr_reader :calls

    def initialize = @calls = []

    def call_rpc(name, *params)
      @calls << [ name, params ]
      ""
    end
  end

  def setup
    @client = RecordingClient.new
    RpmsRpc.configure { |cfg| cfg.client = @client }
  end

  def teardown
    RpmsRpc.reset!
  end

  def test_a_patient_or_visit_that_is_not_a_positive_ien_is_refused_unsent
    [ [ nil, 118 ], [ "0", 118 ], [ 2, "" ], [ 2, "118^1" ], [ "2;3", 118 ] ].each do |dfn, visit|
      assert_equal :invalid_id, RpmsRpc::ClinicalReview.record(dfn, visit)[:error], [ dfn, visit ].inspect
    end
    assert_empty RpmsRpc::ClinicalReview.for_visit(2, "0")
    assert_empty RpmsRpc::ClinicalReview.for_visit(nil, 118)
    assert_empty @client.calls
  end

  # for_visit on the replies the demo image sent as the provider
  # (test/fixtures/captured_replies/clinical-review-for-visit.yml, recorded as
  # flows): the review setup filed on DFN 99902's visit, and the same visit
  # asked for DFN 4 (rpms-rpc#919).
  SLUG = "clinical-review-for-visit"

  def replay(flow)
    replayed = CapturedReplies::ReplayCiaClient.new(CapturedReplies.flow_script(SLUG, flow))
    RpmsRpc.configure { |cfg| cfg.client = replayed }
    result = yield
    @sent = replayed.calls.reject { |c| c[:rpc] == :create_context }.map { |c| [ c[:rpc], c[:params] ] }
    assert_equal CapturedReplies.flow_calls(SLUG, flow), @sent, "#{flow}: what the gem sent"
    result
  end

  def visit = CapturedReplies.flow_calls(SLUG, "for_visit").first.last.first

  # BGOVUPD GET lists by the visit alone, so for_visit reads the visit first
  # (BEHOENCX GETVISIT, PatientVisit.read) and lists only the patient's.
  def test_for_visit_lists_the_reviews_on_the_patients_own_visit
    rows = replay("for_visit") { RpmsRpc::ClinicalReview.for_visit(99_902, visit) }

    assert_equal 1, rows.size, rows.inspect
    assert_equal "ALLERGY LIST REVIEWED", rows.first[:action].to_s.split("~", 2).last
    assert_equal "A", rows.first[:kind]
    assert_equal [ "BEHOENCX GETVISIT", "BGOVUPD GET" ], @sent.map(&:first)
  end

  # DFN 99902's visit asked for DFN 4 answers nil, and only GETVISIT is sent.
  def test_for_visit_answers_only_the_requested_patients_visit
    assert_nil replay("for_visit_another_patients") { RpmsRpc::ClinicalReview.for_visit(4, visit) }
    assert_equal [ "BEHOENCX GETVISIT" ], @sent.map(&:first)
  end
end
