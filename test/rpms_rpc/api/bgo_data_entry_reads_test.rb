# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/chief_complaint"
require "rpms_rpc/api/problem"
require "rpms_rpc/api/pov"
require "rpms_rpc/api/encounter"
require "rpms_rpc/api/procedure"
require_relative "../captured_replies"

# The reads VueCentric's BGO components make as a provider enters a visit's
# problems, purposes of visit, chief complaint and E&M level, on the replies
# bcer-9.0-20261203-78e84d9-ydb sent as the provider
# (test/fixtures/captured_replies/bgo-data-entry-reads.yml, recorded as
# flows), replayed through CiaClient's own reads. The round trip is
# test/live/bgo_data_entry_reads_live_test.rb. rpms-rpc#957.
class BgoDataEntryReadsTest < Minitest::Test
  SLUG = "bgo-data-entry-reads"
  R = RpmsRpc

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

  def test_the_chief_complaint_pick_list
    symptoms = replay("pick_list_symptoms") { R::ChiefComplaint.pick_list(:symptom) }
    assert_equal 29, symptoms.size
    assert_equal({ ien: 31, name: "Cough", body_location_related: false }, symptoms.find { |s| s[:name] == "Cough" })
    assert_equal [ [ "BGOCC GETPL", [ "1" ] ] ], CapturedReplies.flow_calls(SLUG, "pick_list_symptoms")
    requests = replay("pick_list_requests") { R::ChiefComplaint.pick_list(:request) }
    assert_equal [ 51, "Cast Removal" ], requests.first.values_at(:ien, :name)
    assert_equal [], replay("pick_list_none") { R::ChiefComplaint.pick_list(:disease) }
  end

  def test_the_next_problem_id
    assert_equal "DIC-5", replay("next_id") { R::Problem.next_id(4) }
    assert_equal "DIC-1", replay("next_id_not_on_file") { R::Problem.next_id(999_999_999) }, "the routine does not look the patient up"
  end

  def test_asthma_codes_and_their_classes
    assert replay("asthma_code") { R::Problem.asthma_code?("J45.909") }
    assert_equal [ [ "BGOASLK CHKASM", [ "J45.909", "" ] ] ], CapturedReplies.flow_calls(SLUG, "asthma_code")
    refute replay("asthma_code_other") { R::Problem.asthma_code?("I10") }
    assert replay("asthma_code_description") { R::Problem.asthma_code?(nil, description_id: "301485011") }

    assert_equal [ { value: "1", text: "INTERMITTENT" }, { value: "2", text: "MILD PERSISTENT" },
                   { value: "3", text: "MODERATE PERSISTENT" }, { value: "4", text: "SEVERE PERSISTENT" } ],
                 replay("asthma_classes") { R::Problem.asthma_classes("J45.909") }
    assert_equal [ [ "BGOPROB GET CLASS", [ "J45.909^^ASTHMA SEVERITY" ] ] ], CapturedReplies.flow_calls(SLUG, "asthma_classes")
    assert_equal [], replay("asthma_classes_other") { R::Problem.asthma_classes("I10") }
  end

  def test_map_advice_per_concept
    got = replay("map_advice") { R::Problem.map_advice(%w[421092003 44054006]) }
    assert_equal %w[421092003 44054006], got.map { |c| c[:concept_id] }
    assert_equal 13, got.first[:advice].size
    assert_equal "Rule #1   Map Group: 1  Target Code: T78.40XA", got.first[:advice][2]
    assert_equal "Otherwise choose J99", got.first[:advice].last
    assert_equal [ "No mapping advice available" ], got.last[:advice]
  end

  def test_a_subsets_terms
    terms = replay("subset_terms") { R::Problem.subset_terms("EHR IPL ASTHMA DXS") }
    assert_equal 99, terms.size
    assert_equal({ term: "Asthma", description_id: "301485011", concept_id: "195967001", icd_code: "J45.909" },
                 terms.find { |t| t[:concept_id] == "195967001" })
    assert_equal [], replay("subset_terms_none") { R::Problem.subset_terms("NO SUCH SUBSET") }
  end

  def test_the_new_problem_checks
    assert replay("normal_abnormal") { R::Pov.normal_abnormal_qualifier?("364617014") }
    assert_equal [ [ "BGOVPOV1 QUALLK", [ "364617014", "N" ] ] ], CapturedReplies.flow_calls(SLUG, "normal_abnormal")
    refute replay("normal_abnormal_other") { R::Pov.normal_abnormal_qualifier?("301485011") }

    assert_equal({ prompt: "RDNM", choices: [ { name: "Delayed", concept_id: "28087009" }, { name: "Malunion", concept_id: "52090005" },
                                              { name: "NL Union", concept_id: "717128007" }, { name: "Nonunion", concept_id: "33080003" } ] },
                 replay("fracture_healing") { R::Pov.fracture_healing("71620000") })
    assert_nil replay("fracture_healing_none") { R::Pov.fracture_healing("44054006") }, "the routine answers ^"
  end

  def test_an_injury_on_one_of_the_patients_visits
    assert replay("injury") { R::Pov.injury?(4, 7, "72627004") }
    assert_equal [ [ "BEHOENCX GETVISIT", [ "7" ] ], [ "BGOVPOV2 INJURY", [ "72627004", "7" ] ] ],
                 CapturedReplies.flow_calls(SLUG, "injury")
    refute replay("injury_other") { R::Pov.injury?(4, 7, "44054006") }
    assert_nil replay("injury_another_patients_visit") { R::Pov.injury?(4, 1, "72627004") }
    assert_equal [ [ "BEHOENCX GETVISIT", [ "1" ] ] ], CapturedReplies.flow_calls(SLUG, "injury_another_patients_visit"),
                 "only the binding read is sent"
  end

  def test_a_visits_clinic_stop
    assert_equal "13", replay("clinic_stop") { R::Encounter.clinic_stop(4, 7) }
    assert_equal "28", replay("clinic_stop_other") { R::Encounter.clinic_stop(99_902, 13) }
    assert_nil replay("clinic_stop_no_clinic") { R::Encounter.clinic_stop(4, 4) }
    assert_nil replay("clinic_stop_another_patients_visit") { R::Encounter.clinic_stop(4, 1) }
    assert_equal [ [ "BEHOENCX GETVISIT", [ "1" ] ] ], CapturedReplies.flow_calls(SLUG, "clinic_stop_another_patients_visit"),
                 "only the binding read is sent"
  end

  def test_em_service_levels
    outpatient = replay("em_levels_outpatient") { R::Procedure.em_service_levels(clinic_stop: "01") }
    assert_equal [ [ "BGOVEM GETSL", [ "01", "" ] ] ], CapturedReplies.flow_calls(SLUG, "em_levels_outpatient")
    assert_equal 15, outpatient.size
    assert_equal({ service_type_ien: 6, service_type: "OFFICE OR OTHER OUTPATIENT SERVICES", level_iens: [ 1, 2 ],
                   level: "OFFICE VISIT", codes: 9 }, outpatient.first, "levels of one name are one row")
    assert_equal 0, outpatient.find { |l| l[:level] == "BEHAVIORAL HEALTH CARE MANAGEMENT" }[:codes], "a level with no code"

    inpatient = replay("em_levels_inpatient") { R::Procedure.em_service_levels }
    assert_equal [ "HOSPITAL INPATIENT AND OBSERVATION CARE SERVICES" ], inpatient.map { |l| l[:service_type] }.uniq
    assert_equal 7, inpatient.size
  end

  def test_em_codes_of_levels
    codes = replay("em_codes") { R::Procedure.em_codes(6, [ 1, 2 ]) }
    assert_equal [ [ "BGOVEM GETDATA", [ "6;1;2", "" ] ] ], CapturedReplies.flow_calls(SLUG, "em_codes")
    assert_equal 9, codes.size, "as many as em_service_levels counts"
    assert_equal({ cpt_code: nil, description: nil, history_and_exam: "MEDICALLY APPROPRIATE", decision_making: "STRAIGHTFORWARD",
                   time: "15 MINUTES", age: nil, patient_type: "NEW", appointment_time: nil, cpt_ien: 99_202 }, codes.first,
                 "the build's CPT file holds no entry for the pointer, so no code or description")
    assert_equal %w[NEW ESTABLISHED], codes.map { |c| c[:patient_type] }.uniq

    preventive = replay("em_codes_preventive") { R::Procedure.em_codes(6, [ 3 ]) }
    assert_equal 7, preventive.size
    for_patient = replay("em_codes_for_a_patient") { R::Procedure.em_codes(6, [ 3 ], dfn: 99_902) }
    assert_equal [ ">=40 and <65 yrs" ], for_patient.map { |c| c[:age] }, "only the patient's age range"
    assert_equal [ [ "BGOVEM GETDATA", [ "6;3", "99902" ] ] ], CapturedReplies.flow_calls(SLUG, "em_codes_for_a_patient")
  end

  def test_an_id_or_input_the_routine_cannot_take_sends_nothing
    RpmsRpc.configure { |cfg| cfg.client = CapturedReplies::ReplayCiaClient.new({}) }
    assert_nil R::Problem.next_id("0")
    assert_nil R::Problem.asthma_code?(nil)
    assert_nil R::Problem.asthma_code?("J45^909")
    assert_nil R::Problem.asthma_code?("J45.909", description_id: "301;485")
    assert_nil R::Problem.asthma_classes("J45.909", category: "")
    assert_nil R::Problem.subset_terms(" ")
    assert_equal [], R::Problem.map_advice([])
    assert_nil R::Pov.normal_abnormal_qualifier?("3644^1")
    assert_nil R::Pov.fracture_healing(-1)
    assert_nil R::Pov.injury?(4, "7;1", "72627004")
    assert_nil R::Encounter.clinic_stop(4, nil)
    assert_nil R::Procedure.em_codes(6, [])
    assert_nil R::Procedure.em_codes(6, [ 1 ], dfn: "4^1")
    assert_raises(ArgumentError) { R::ChiefComplaint.pick_list(:other) }
    assert_raises(ArgumentError) { R::Problem.map_advice([ "4405^4006" ]) }
    assert_raises(ArgumentError) { R::Procedure.em_service_levels(clinic_stop: "1;2") }
    assert_raises(ArgumentError) { R::Procedure.em_service_levels(service_type: "A^B") }
  end
end
