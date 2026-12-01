# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/exam_component"
require "rpms_rpc/api/health_factor"
require "rpms_rpc/api/patient_education"
require_relative "../captured_replies"

# The lists VueCentric's PCC data entry components offer, on the replies the
# IRIS release sent as the provider
# (test/fixtures/captured_replies/pcc-entry-pickers.yml, recorded as flows),
# replayed through CiaClient's own reads. The round trip is
# test/live/pcc_entry_pickers_live_test.rb.
class PccEntryPickersTest < Minitest::Test
  SLUG = "pcc-entry-pickers"
  ExamComponent = RpmsRpc::ExamComponent
  HealthFactor = RpmsRpc::HealthFactor
  PatientEducation = RpmsRpc::PatientEducation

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

  def test_the_exam_types_offered_for_entry
    types = replay("exam_entry_types") { ExamComponent.entry_types }
    assert_equal 25, types.size
    assert_equal({ ien: 3, name: "DIABETIC EYE EXAM", code: "03", cpt_ien: nil }, types.first)
    assert_equal({ ien: 30, name: "AUDITORY EVOKED POTENTIAL", code: "31", cpt_ien: 92_585 }, types.find { |t| t[:ien] == 30 })
    refute(types.any? { |t| t[:code] == "40" }, "nutritional screening is not offered")
  end

  def test_the_results_an_exam_may_be_recorded_with
    assert_equal [ "ABNORMAL", "NORMAL/NEGATIVE", "REFERRAL NEEDED" ], replay("exam_results") { ExamComponent.results(3) }
    assert_equal [ [ "BGOVEXAM GETRSLTS", [ "3" ] ] ], CapturedReplies.flow_calls(SLUG, "exam_results")
    assert_equal [], replay("exam_results_not_on_file") { ExamComponent.results(99_999) }
  end

  def test_the_health_factors_offered_for_entry
    all = replay("health_factor_entry_types") { HealthFactor.entry_types }
    assert_equal 221, all.size
    assert_equal({ ien: 2, name: "CURRENT SMOKER, STATUS UNKNOWN", category: "TOBACCO (SMOKING)", sex: nil, entry_type: "F",
                   quantity_phrase: "NUMBER OF PACKS/DAY", level_phrase: nil, dated: false }, all.first)
    assert(all.find { |f| f[:ien] == 3 }[:dated], "CURRENT SMOKELESS is on BGO HF START/END DATES")

    learning = replay("health_factor_learning_types") { HealthFactor.entry_types(learning_only: true) }
    assert_equal 21, learning.size
    assert_equal [ [ "BGOVHF GETTYPES", [ "2" ] ] ], CapturedReplies.flow_calls(SLUG, "health_factor_learning_types")
    assert_equal({ ien: 50, name: "LEARNING PREFERENCE", category: "LEARNING PREFERENCE", sex: nil, entry_type: "C",
                   quantity_phrase: nil, level_phrase: nil, dated: false }, learning.first)
    assert_empty learning.map { |f| f[:ien] } - all.map { |f| f[:ien] }
  end

  def test_a_topics_category_and_the_problem_lists_subtopics
    assert_equal "HYPERTENSION", replay("topic_category") { PatientEducation.topic_category(1) }
    assert_nil replay("topic_category_not_on_file") { PatientEducation.topic_category(99_999) }

    subtopics = replay("problem_subtopics") { PatientEducation.problem_subtopics }
    assert_equal 6, subtopics.size
    assert_equal({ sequence: 1, name: "DISEASE PROCESS", mnemonic: "DP" }, subtopics.first)
    assert_equal({ sequence: 6, name: "PREVENTION", mnemonic: "P" }, subtopics.last)
  end

  # A reply that is not the routine's raises rather than reading as an
  # answer: each flow's own replies, with the read's reply replaced.
  def test_a_reply_that_is_not_the_routines_raises
    {
      [ "exam_entry_types", "BGOVEXAM GETTYPES", "5\x00DIABETIC EYE EXAM^03" ] => -> { ExamComponent.entry_types },
      [ "health_factor_entry_types", "BGOVHF GETTYPES", "5\x00CURRENT SMOKER^TOBACCO (SMOKING)^^F^2^^" ] => -> { HealthFactor.entry_types },
      [ "health_factor_entry_types", "BGOVHF GETTYPES", "5\x00CURRENT SMOKER^TOBACCO (SMOKING)^^F^^^^0" ] => -> { HealthFactor.entry_types },
      [ "topic_category", "BGOVPED GETNAME", "5\x00HYPERTENSION\rDIABETES" ] => -> { PatientEducation.topic_category(1) },
      [ "problem_subtopics", "BGOVPED2 TOPIC", "5\x00DISEASE PROCESS^DP" ] => -> { PatientEducation.problem_subtopics },
      [ "exam_results", "BGOVEXAM GETRSLTS", "5\x00-1^Exam not found" ] => -> { ExamComponent.results(3) }
    }.each do |(flow, rpc, reply), read|
      script = CapturedReplies.flow_script(SLUG, flow).merge(rpc => [ reply.b ])
      RpmsRpc.configure { |cfg| cfg.client = CapturedReplies::ReplayCiaClient.new(script) }
      assert_raises(RpmsRpc::Client::RpcError, "#{rpc} answered #{reply.inspect}") { read.call }
    end
  end

  # Nothing is sent for an argument that cannot be one.
  def test_nothing_is_sent_for_an_argument_that_is_not_one
    @client = CapturedReplies::ReplayCiaClient.new({})
    RpmsRpc.configure { |cfg| cfg.client = @client }
    assert_nil ExamComponent.results("3^1")
    assert_nil ExamComponent.results(0)
    assert_nil ExamComponent.results("DIABETIC EYE EXAM")
    assert_nil PatientEducation.topic_category("1^2")
    assert_nil PatientEducation.topic_category(nil)
    assert_empty @client.calls
  end
end
