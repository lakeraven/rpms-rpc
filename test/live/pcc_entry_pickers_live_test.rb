# frozen_string_literal: true

require_relative "live_helper"
require_relative "wire_reads"
require "rpms_rpc/api/exam_component"
require "rpms_rpc/api/health_factor"
require "rpms_rpc/api/patient_education"

# The lists VueCentric's PCC data entry components offer, as the provider
# (rpms-rpc#957), each checked against the file it reads:
#
# - ExamComponent.entry_types (BGOVEXAM GETTYPES): the EXAM (#9999999.15)
#   entries not INACTIVE (.04), less CODE 40, with NAME, CODE and CPT as filed.
# - ExamComponent.results (BGOVEXAM GETRSLTS): every exam offered allows a
#   result, REFERRAL NEEDED exactly when its CODE is not 44 or 51
#   (VXAM04C^AUPNCIX), and each V EXAM (#9000010.13) on file has a RESULT
#   (.04) its exam allows; [] for an exam not on file.
# - HealthFactor.entry_types (BGOVHF GETTYPES): the HEALTH FACTORS
#   (#9999999.64) entries not inactive (.13), with each field as filed; the
#   learning ones are exactly those whose CATEGORY is a category (.1 C)
#   named for learning ($$ISLEARN^BGOVHF).
# - PatientEducation.topic_category (BGOVPED GETNAME): each EDUCATION TOPICS
#   (#9999999.09) entry with a MAJOR TOPIC (.07) answers its name; nil for a
#   topic not on file.
# - PatientEducation.problem_subtopics (BGOVPED2 TOPIC): each subtopic is a
#   #9001002.5 entry, its name and mnemonic (.02) as filed.
#
# Reads only.
class PccEntryPickersLiveTest < LiveSpec::Test
  include WireReads

  runs_as :provider

  SEED_CHANGED = "the seed may have changed: is this the demo image?"
  NOT_ON_FILE = 999_999

  def blank_nil(value) = value.to_s.strip.empty? ? nil : value

  def test_the_exam_types_offered_are_the_active_exams_less_nutritional_screening
    filed = listed("9999999.15", ".01;.02;.04;.11").reject { |e| e[:pieces][2] == "1" || e[:pieces][1] == "40" }
    refute_empty filed, SEED_CHANGED
    expected = filed.map do |e|
      name, code, _inactive, cpt = e[:pieces]
      { ien: e[:ien].to_i, name: name, code: code, cpt_ien: blank_nil(cpt)&.to_i }
    end
    assert_equal expected, RpmsRpc::ExamComponent.entry_types
  end

  def test_the_results_an_exam_allows
    types = RpmsRpc::ExamComponent.entry_types
    allowed = types.to_h { |t| [ t[:ien], RpmsRpc::ExamComponent.results(t[:ien]) ] }
    types.each do |t|
      refute_empty allowed[t[:ien]], "exam #{t[:ien]} #{t[:name]}"
      assert_equal !%w[44 51].include?(t[:code]), allowed[t[:ien]].include?("REFERRAL NEEDED"), "exam #{t[:ien]}, CODE #{t[:code]}"
    end
    recorded = listed("9000010.13", ".01;.04E")
    refute_empty recorded, SEED_CHANGED
    recorded.each do |v|
      exam, result = v[:pieces]
      assert_includes allowed.fetch(exam.to_i) { RpmsRpc::ExamComponent.results(exam) }, result, "V EXAM #{v[:ien]}"
    end
    assert_equal [], RpmsRpc::ExamComponent.results(NOT_ON_FILE)
  end

  def test_the_health_factors_offered_are_the_active_ones_as_filed
    filed = listed("9999999.64", ".01;.03;.05;.1;.11;.12;.13")
    names = filed.to_h { |e| [ e[:ien], e[:pieces][0] ] }
    active = filed.select { |e| e[:pieces][6].to_s.empty? }
    refute_empty active, SEED_CHANGED
    offered = RpmsRpc::HealthFactor.entry_types
    expected = active.map do |e|
      name, category, sex, type, quantity, level = e[:pieces]
      [ e[:ien].to_i, name, blank_nil(names[category]), blank_nil(sex), blank_nil(type), blank_nil(quantity), blank_nil(level) ]
    end
    assert_equal expected, offered.map { |f| f.values_at(:ien, :name, :category, :sex, :entry_type, :quantity_phrase, :level_phrase) }

    types = filed.to_h { |e| [ e[:ien], e[:pieces][3] ] }
    learning = active.select { |e| names[e[:pieces][1]].to_s.include?("LEARN") && types[e[:pieces][1]] == "C" }
    refute_empty learning, SEED_CHANGED
    assert_equal learning.map { |e| e[:ien].to_i }, RpmsRpc::HealthFactor.entry_types(learning_only: true).map { |f| f[:ien] }
  end

  def test_a_topics_category_is_its_major_topic
    topics = listed("9999999.09", ".01;.07E").reject { |t| t[:pieces][1].to_s.empty? }
    refute_empty topics, SEED_CHANGED
    topics.each do |t|
      assert_equal t[:pieces][1], RpmsRpc::PatientEducation.topic_category(t[:ien]), "topic #{t[:ien]} #{t[:pieces][0]}"
    end
    assert_nil RpmsRpc::PatientEducation.topic_category(NOT_ON_FILE)
  end

  def test_the_problem_lists_subtopics_are_entries_as_filed
    filed = listed("9001002.5", ".01;.02").to_h { |e| [ e[:pieces][0], blank_nil(e[:pieces][1]) ] }
    subtopics = RpmsRpc::PatientEducation.problem_subtopics
    refute_empty subtopics, SEED_CHANGED
    assert_equal (1..subtopics.size).to_a, subtopics.map { |s| s[:sequence] }
    subtopics.each do |s|
      assert filed.key?(s[:name]), "#{s[:name]} is a #9001002.5 entry"
      assert_equal filed[s[:name]], s[:mnemonic], s[:name]
    end
  end
end
