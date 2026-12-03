# frozen_string_literal: true

require_relative "live_helper"
require_relative "wire_reads"
require "rpms_rpc/api/chief_complaint"
require "rpms_rpc/api/problem"
require "rpms_rpc/api/pov"
require "rpms_rpc/api/encounter"
require "rpms_rpc/api/procedure"
require "rpms_rpc/api/terminology"

# The reads VueCentric's BGO components make as a provider enters a visit's
# problems, purposes of visit, chief complaint and E&M level, through the
# gem's wrappers, as the provider (rpms-rpc#957), each checked against the
# file it reads or the read that answers the same question:
#
# - ChiefComplaint.pick_list (BGOCC GETPL): BGO CHIEF COMPLAINT PICK LIST
#   (#90362.2) entries of the type.
# - Problem.next_id (BGOPROB NEXTID): the facility's abbreviation and one past
#   the patient's highest PROBLEM (#9000011) number.
# - Problem.subset_terms, asthma_code? and asthma_classes (BGOSNLK SUBSET,
#   BGOASLK CHKASM, BGOPROB GET CLASS): the subset's terms as BSTS's own
#   search finds them, each an asthma code, with the classification's output
#   values (#9001002.911).
# - Problem.map_advice (BGOPROB2 MAP): the advice targets the ICD code BSTS
#   maps the concept to.
# - Pov.normal_abnormal_qualifier?, injury? and fracture_healing (BGOVPOV1
#   QUALLK and FRAC, BGOVPOV2 INJURY): as BSTS's concept detail and ICD map
#   answer; nothing for another patient's visit.
# - Encounter.clinic_stop (BGOUTL VCLN): the visit's CLINIC (#9000010 .08)
#   AMIS code (#40.7, 1); nothing for another patient's visit.
# - Procedure.em_service_levels and em_codes (BGOVEM GETSL, GETDATA): the
#   service type (#90362.25) and its levels' print names (#90362.251), and
#   each level's codes (#90362.2511), as many as the level counts.
#
# Reads only.
class BgoDataEntryReadsLiveTest < LiveSpec::Test
  include WireReads

  runs_as :provider

  ONE = 4 # DEMO,PATIENT ONE: four problems, visit 7 at DEMO PRIMARY CARE
  TWO = 99_902 # DEMO,PATIENT TWO: visit 1
  ASTHMA_SUBSET = "EHR IPL ASTHMA DXS"
  ABNORMAL_SUBSET = "EHR IPL PROMPT ABN FINDINGS"
  SEED_CHANGED = "the seed may have changed: is this the demo image?"

  def test_the_chief_complaint_pick_list_is_the_types_entries
    filed = listed("90362.2", ".01;.02;.03", xref: "#").select { |e| e[:pieces][1] == "1" }
    refute_empty filed, SEED_CHANGED
    got = RpmsRpc::ChiefComplaint.pick_list(:symptom)
    assert_equal filed.map { |e| [ e[:ien].to_i, e[:pieces][0], e[:pieces][2] == "1" ] },
                 got.map { |c| c.values_at(:ien, :name, :body_location_related) }
  end

  def test_the_next_problem_id_follows_the_patients_highest_number
    numbers = listed("9000011", ".02;.07").select { |e| e[:pieces][0] == ONE.to_s }.map { |e| e[:pieces][1].to_i }
    refute_empty numbers, SEED_CHANGED
    abbreviation = entry("9999999.06", client.division[:ien], ".08").dig(".08", :external)
    assert_equal "#{abbreviation}-#{numbers.max + 1}", RpmsRpc::Problem.next_id(ONE)
  end

  def test_the_asthma_subsets_terms_are_asthma_codes_with_classes
    terms = RpmsRpc::Problem.subset_terms(ASTHMA_SUBSET)
    refute_empty terms, SEED_CHANGED
    found = RpmsRpc::Terminology.search("Asthma", max: 10, subsets: [ ASTHMA_SUBSET ])
    refute_empty found
    assert_empty found.map { |t| t[:concept_id] } - terms.map { |t| t[:concept_id] }, "BSTS's search of the subset finds its terms"
    terms.first(10).each do |term|
      assert RpmsRpc::Problem.asthma_code?(nil, description_id: term[:description_id]), "#{term[:term]} is an asthma code"
    end
    refute RpmsRpc::Problem.asthma_code?("I10")

    classes = RpmsRpc::DdrFileman.lister(file: "9001002.911", iens: ",1,", fields: ".01;.02", flags: "IP")[:entries]
    assert_equal classes.map { |e| e[:pieces].first(2) }, RpmsRpc::Problem.asthma_classes("J45.909").map { |c| c.values_at(:value, :text) }
    assert_equal [], RpmsRpc::Problem.asthma_classes("I10")
  end

  def test_map_advice_targets_the_icd_code_bsts_maps_the_concept_to
    allergy = RpmsRpc::Terminology.search("Allergic disorder of respiratory system", max: 5).find { |t| t[:concept_id] == "421092003" } || flunk(SEED_CHANGED)
    advice = RpmsRpc::Problem.map_advice([ "421092003", "44054006" ])
    assert_equal %w[421092003 44054006], advice.map { |a| a[:concept_id] }
    targets = advice.first[:advice].filter_map { |line| line[/Target Code: (\S+)/, 1] }
    assert_includes targets, allergy[:icd].first.delete_suffix("."), "BSTS writes J99 as J99."
  end

  def test_the_new_problem_checks_answer_as_bsts_concept_detail
    child = RpmsRpc::Problem.subset_terms(ABNORMAL_SUBSET).find { |t| t[:concept_id] == "243788004" } || flunk(SEED_CHANGED)
    found = RpmsRpc::Terminology.search(child[:term], max: 5, subsets: [ ABNORMAL_SUBSET ]).find { |t| t[:concept_id] == child[:concept_id] }
    detail = RpmsRpc::Terminology.concept(found[:dts_id])
    assert detail[:prompt_abnormal_finding], "BSTS asks for a finding on #{child[:term]}"
    assert RpmsRpc::Pov.normal_abnormal_qualifier?(child[:description_id])
    refute RpmsRpc::Pov.normal_abnormal_qualifier?("301485011"), "Asthma asks for no qualifier"

    healing = RpmsRpc::Pov.fracture_healing("71620000")
    assert_includes healing[:choices].map { |c| c[:name] }, "Nonunion"
    assert_nil RpmsRpc::Pov.fracture_healing("44054006")
  end

  def test_an_injury_is_an_injury_code_on_the_visits_date
    graft = RpmsRpc::Terminology.search("graft rejection", max: 5).find { |t| t[:concept_id] == "72627004" } || flunk(SEED_CHANGED)
    assert_equal [ "T86.91" ], graft[:icd]
    assert_operator entry("9000010", 7, ".01").dig(".01", :internal).to_i, :>, 3_151_001, "visit 7 is after the ICD-10 date"
    assert RpmsRpc::Pov.injury?(ONE, 7, "72627004"), "a T code below T89"
    refute RpmsRpc::Pov.injury?(ONE, 7, "44054006"), "E11.9"
    assert_nil RpmsRpc::Pov.injury?(ONE, 1, "72627004"), "visit 1 is DFN #{TWO}'s"
  end

  def test_a_visits_clinic_stop_is_its_clinics_amis_code
    stop = entry("9000010", 7, ".05;.08")
    assert_equal ONE.to_s, stop.dig(".05", :internal), SEED_CHANGED
    code = entry("40.7", stop.dig(".08", :internal), "1").dig("1", :internal)
    assert_equal code, RpmsRpc::Encounter.clinic_stop(ONE, 7)
    assert_nil RpmsRpc::Encounter.clinic_stop(ONE, 1), "visit 1 is DFN #{TWO}'s"
  end

  def test_em_levels_and_their_codes_are_the_service_types
    levels = RpmsRpc::Procedure.em_service_levels(clinic_stop: "01")
    refute_empty levels, SEED_CHANGED
    type = levels.first[:service_type_ien]
    assert_equal [ type ], levels.map { |l| l[:service_type_ien] }.uniq
    assert_equal entry("90362.25", type, ".01").dig(".01", :external), levels.first[:service_type]
    filed = RpmsRpc::DdrFileman.lister(file: "90362.251", iens: ",#{type},", fields: ".01;.02", flags: "P")[:entries]
                                       .to_h { |e| [ e[:ien].to_i, e[:pieces] ] }
    levels.each do |level|
      level[:level_iens].each { |ien| assert_equal level[:level], filed.fetch(ien)[1], "level #{ien}'s print name" }
    end

    levels.reject { |l| l[:codes].zero? }.first(3).each do |level|
      codes = RpmsRpc::Procedure.em_codes(type, level[:level_iens])
      assert_equal level[:codes], codes.size, "#{level[:level]}: as many codes as it counts"
      assert_equal level[:level_iens].map { |ien| filed.fetch(ien)[0] }.uniq.sort, codes.map { |c| c[:patient_type] }.uniq.sort
      assert(codes.all? { |c| c[:cpt_ien].positive? })
    end
  end
end
