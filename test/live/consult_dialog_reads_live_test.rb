# frozen_string_literal: true

require_relative "live_helper"
require_relative "wire_reads"
require "rpms_rpc/api/consult"

# The consult dialog's reads VueCentric makes, as the provider
# (rpms-rpc#957), each checked against the file it reads or the routine's
# rule:
#
# - Consult.fetch_text (ORQQCN DETAIL): the request's TO SERVICE (#123.5) and
#   STATUS (#100.01) as filed, and another patient's request answers nil.
# - Consult.services (ORQQCN SVC W/SYNONYMS): each service's name and
#   SERVICE USAGE on REQUEST SERVICES (#123.5), its parent in the tree,
#   and its ORDERABLE ITEMS (#101.43) entry, whose ID is IEN;99CON.
# - Consult.provisional_diagnosis_prompt (ORQQCN PROVDX): the service's
#   PROVISIONAL DX PROMPT and INPUT (#123.5, 1.01 and 1.02), required free
#   text where unset.
# - Consult.prerequisites (ORQQCN2 GET PREREQUISITE): the service's
#   PREREQUISITE (#123.5, 125), which no demo service has.
# - Consult.unresolved (ORQQCN UNRESOLVED): the ORWOR SHOW CONSULTS
#   parameter, and nothing to complete for a patient with no requests.
#
# Reads only.
class ConsultDialogReadsLiveTest < LiveSpec::Test
  include WireReads

  runs_as :provider

  DFN = 99_902 # DEMO,PATIENT TWO, the demo patient with the seeded CARDIOLOGY request
  SEED_CHANGED = "the seed may have changed: is this the demo image?"

  def test_text_is_the_patients_request_as_filed
    request = RpmsRpc::Consult.for_patient(DFN).first || flunk("DFN #{DFN} has no request; #{SEED_CHANGED}")
    record = RpmsRpc::Consult.find(DFN, request[:ien])
    service = entry("123.5", record[:to_service_ien], ".01").dig(".01", :internal)
    status = entry("100.01", record[:status_ien], ".01").dig(".01", :internal)

    lines = RpmsRpc::Consult.fetch_text(DFN, request[:ien]).split("\n")
    assert_includes lines, "To Service:            #{service}"
    assert_includes lines, "Status:                #{status}"
    assert_match(/\A=+ END =+\z/, lines.last)

    other = listed("2", ".01").find { |p| p[:ien] != DFN.to_s } || flunk("no other patient on #2; #{SEED_CHANGED}")
    refute(RpmsRpc::Consult.for_patient(other[:ien]).any? { |r| r[:ien] == request[:ien] }, SEED_CHANGED)
    assert_nil RpmsRpc::Consult.fetch_text(other[:ien], request[:ien]), "request #{request[:ien]} is DFN #{DFN}'s"
    assert_nil RpmsRpc::Consult.fetch_text(DFN, 999_999_999)
  end

  def test_the_service_tree_is_the_request_services_file
    tree = RpmsRpc::Consult.services(purpose: :display)
    refute_empty tree, SEED_CHANGED
    assert_equal "ALL SERVICES", tree.first[:name]
    services = tree.reject { |s| s[:synonym] }
    services.each do |s|
      filed = entry("123.5", s[:ien], ".01;2")
      assert_equal filed.dig(".01", :internal), s[:name], "service #{s[:ien]}"
      assert_equal RpmsRpc::Consult::SERVICE_USAGE.fetch(filed.dig("2", :internal).to_s), s[:usage], "service #{s[:ien]}'s usage"
      assert_equal services.any? { |c| c[:parent_ien] == s[:ien] }, s[:has_children], "service #{s[:ien]}'s children"
      assert_includes [ nil ] + services.map { |p| p[:ien] }, s[:parent_ien]
      next unless s[:orderable_ien]

      assert_equal "#{s[:ien]};99CON", entry("101.43", s[:orderable_ien], "2").dig("2", :internal), "service #{s[:ien]}'s orderable item"
    end
    ordering = RpmsRpc::Consult.services
    assert_empty ordering - tree, "ordering lists no service the display tree does not"
    assert_empty RpmsRpc::Consult.services(start_ien: 999_999)
  end

  def test_the_provisional_diagnosis_prompt_is_the_services
    filed = listed("123.5", ".01;1.01;1.02")
    assert(filed.any? { |s| !s[:pieces][1].to_s.empty? }, "a service that sets its prompt; #{SEED_CHANGED}")
    filed.each do |s|
      prompt = s[:pieces][1].to_s.empty? ? "R" : s[:pieces][1]
      input = s[:pieces][2].to_s.empty? ? "F" : s[:pieces][2]
      assert_equal({ prompt: RpmsRpc::Consult::PROVISIONAL_DX_PROMPT.fetch(prompt), input: RpmsRpc::Consult::PROVISIONAL_DX_INPUT.fetch(input) },
                   RpmsRpc::Consult.provisional_diagnosis_prompt(s[:ien]), "service #{s[:ien]} (#{s[:pieces][0]})")
    end
    assert_nil RpmsRpc::Consult.provisional_diagnosis_prompt(999_999)
  end

  def test_prerequisites_are_the_services
    listed("123.5", ".01").each do |s|
      assert_empty entry("123.5", s[:ien], "125").dig("125", :text), "service #{s[:ien]} has a PREREQUISITE; #{SEED_CHANGED}"
      assert_nil RpmsRpc::Consult.prerequisites(DFN, s[:ien]), "service #{s[:ien]}"
    end
  end

  def test_unresolved_requests
    shown = value("ORWU PARAM", "ORWOR SHOW CONSULTS") == "1"
    got = RpmsRpc::Consult.unresolved(DFN)
    assert_equal shown, got[:show_consults]
    assert_includes [ true, false ], got[:completable]

    other = listed("2", ".01").find { |p| p[:ien] != DFN.to_s && RpmsRpc::Consult.for_patient(p[:ien]).empty? } ||
            flunk("no patient without requests; #{SEED_CHANGED}")
    assert_equal({ completable: false, show_consults: shown }, RpmsRpc::Consult.unresolved(other[:ien]), "DFN #{other[:ien]} has no request")
  end
end
