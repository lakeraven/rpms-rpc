# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc/version"
require "rpms_rpc/api/patient"
require "rpms_rpc/api/problem"
require "rpms_rpc/api/medication"
require "rpms_rpc/api/health_summary"
require "rpms_rpc/api/note_template"
require "rpms_rpc/api/order"
require "rpms_rpc/api/symptom"
require "rpms_rpc/api/vital"
require "rpms_rpc/api/referral"
require_relative "../captured_replies"

# Issue #259: each read call sends the formal list its routine declares.
#
# The formal lists are the routines' own label lines on a built 9.0 YottaDB
# image (the registry's formal_params column, cited per test). The first
# formal is the return variable the broker supplies; the gem's P1 fills the
# second, and so on. A frame that stops short leaves the next formal
# undefined and the call dies in M (%YDB-E-LVUNDEF) before it answers.
#
# These tests pin the FRAME. Each frame is answered by the reply the pinned
# build sent to exactly that frame, for demo patient DFN 4
# (test/fixtures/captured_replies/read-call-formals.yml and
# read-call-formals-bmcrpc.yml; the brief header's replies are
# patient-brief-header.yml; the health summary's are health-summary.yml),
# replayed through CiaClient.
class ReadCallFormalsTest < Minitest::Test
  DFN = "4"
  VSTR = "349;3260514.09;A;2090059"
  SLUG = "read-call-formals"
  BRIEF_HEADER = { "ptinfo" => "BEHOPTCX PTINFO", "getbdp" => "BEHOPTPC GETBDP", "cwad" => "ORWPT CWAD" }.freeze

  # Every RPC these tests send, answered with its captured replies in order.
  def script
    captures = CapturedReplies.file(SLUG).fetch("captures")
    script = captures.group_by { |c| c["rpc"] || "ORQQPS LIST" }.transform_values { |cs| cs.map { |c| c.fetch("raw_return").b } }
    script["BMC SEARCH REFERRAL"] = [ CapturedReplies.raw("read-call-formals-bmcrpc", "dfn_4") ]
    # DFN 4's orders, which Order.result lists first (rpms-rpc#919).
    script["ORWORR AGET"] = [ CapturedReplies.raw("order-consult-lab-reads", "order_summaries/1") ]
    BRIEF_HEADER.each { |name, rpc| script[rpc] = [ CapturedReplies.raw("patient-brief-header", name) ] }
    script
  end

  def setup
    @client = CapturedReplies::ReplayCiaClient.new(script)
    RpmsRpc.configure { |cfg| cfg.client = @client }
  end

  def teardown
    RpmsRpc.reset!
  end

  def calls = @client.calls.reject { |c| c[:rpc] == :create_context }

  # The health summary flow's replies, as the build sent them to DFN 4.
  def replay_health_summary
    @client = CapturedReplies::ReplayCiaClient.new(CapturedReplies.flow_script("health-summary", "for_patient"))
    RpmsRpc.configure { |cfg| cfg.client = @client }
  end

  def params_sent_to(rpc)
    call = calls.find { |c| c[:rpc] == rpc }
    refute_nil call, "#{rpc} was not called"
    call[:params]
  end

  # LIST(ORY,ORPT,ORSTRTDT,ORSTOPDT)^ORQQPS (ORQQPS.m:4). OCL^PSOORRL
  # $G's both dates and defaults the start to 120 days back when it is
  # empty (PSOORRL.m:15).
  def test_medication_for_patient_sends_dfn_and_both_dates
    RpmsRpc::Medication.for_patient(DFN)
    assert_equal [ DFN, "", "" ], params_sent_to("ORQQPS LIST")
  end

  # ACTIVE(LST,DFN) (ORWPS.m:17): return array LST is broker-supplied; only DFN
  # is sent from the client (broker_8994: ORWPS ACTIVE^ACTIVE^ORWPS^2).
  def test_medication_active_for_patient_sends_dfn_only
    RpmsRpc::Medication.active_for_patient(DFN)
    assert_equal [ DFN ], params_sent_to("ORWPS ACTIVE")
  end

  # LIST(ORPY,DFN,STATUS)^ORQQPL (ORQQPL.m:3-5): STATUS "" = all problems.
  def test_problem_for_patient_sends_dfn_and_status
    refute_empty RpmsRpc::Problem.for_patient(DFN), "DFN 4 has problems on file"
    assert_equal [ DFN, "" ], params_sent_to("ORQQPL LIST")
  end

  # DETAIL(Y,DFN,PROBIEN,ID)^ORQQPL (ORQQPL.m:21): the problem IEN is the
  # THIRD formal, so a problem detail needs the patient in front of it.
  def test_problem_details_sends_dfn_then_problem_ien
    RpmsRpc::Problem.details(DFN, "4")
    assert_equal [ DFN, "4" ], params_sent_to("ORQQPL DETAIL")
  end

  # EDLOAD(RETURN,DA,GMPROV,GMPVAMC)^ORQQPL1 (ORQQPL1.m:83): the problem IEN,
  # the provider DUZ, then the facility (an INSTITUTION #4 IEN; DUZ(2) in
  # the roll-and-scroll Problem List, GMPLUTL.m:89). GETFLDS^GMPLEDT3 reads
  # GMPVAMC unconditionally (GMPLEDT3.m:55), so an IEN-only frame died in M.
  def test_problem_edit_load_sends_ien_provider_then_institution
    refute_nil RpmsRpc::Problem.edit_load(DFN, "4", provider_duz: 206, institution_ien: 7819)
    assert_equal [ "4", "206", "7819" ], params_sent_to("ORQQPL EDIT LOAD")
  end

  def test_problem_edit_load_requires_the_provider_and_the_institution
    assert_raises(ArgumentError) { RpmsRpc::Problem.edit_load(DFN, "4", provider_duz: nil, institution_ien: 7819) }
    assert_raises(ArgumentError) { RpmsRpc::Problem.edit_load(DFN, "4", provider_duz: 206, institution_ien: nil) }
    assert_empty calls, "a frame must not go out without both formals"
  end

  def test_problem_edit_load_sends_nothing_for_an_invalid_ien
    assert_nil RpmsRpc::Problem.edit_load(DFN, "0", provider_duz: 206, institution_ien: 7819)
    assert_empty calls
  end

  # RPT(ROOT,DFN,RPTID,HSTYPE,DTRANGE,EXAMID,ALPHA,OMEGA)^ORWRP (ORWRP.m:88).
  # The IHS Health Summary is report ID "IHS" in file 101.24 (HS^ORWRPBHS);
  # HSTYPE is the IHS summary type IEN the site lists, ADULT REGULAR (7) on
  # the pinned build (rpms-rpc#662). Answered by health-summary.yml.
  def test_health_summary_for_patient_sends_the_seven_report_formals
    replay_health_summary
    refute_equal "ERROR", RpmsRpc::HealthSummary.for_patient(DFN)[:type]
    assert_equal [ DFN, "IHS", "7", "", "", "", "" ], params_sent_to("ORWRP REPORT TEXT")
  end

  def test_health_summary_component_data_sends_the_seven_report_formals
    replay_health_summary
    refute_nil RpmsRpc::HealthSummary.component_data(DFN, :medications)
    assert_equal [ DFN, "IHS", "7", "", "", "", "" ], params_sent_to("ORWRP REPORT TEXT")
  end

  # GETTEXT(TIUY,DFN,VSTR,TIUX)^TIUSRVT (TIUSRVT.m:67) expands the
  # boilerplate TEXT it is handed: BLRPLT^TIUSRVD reads @ROOT@(n,0)
  # (TIUSRVD.m:82-83) with ROOT="TIUX", so each line goes over as TIUX(n,0).
  # The build expands both objects for DFN 4, which only a frame it read can do.
  def test_note_template_text_sends_dfn_visit_and_text_as_n_0_nodes
    text = RpmsRpc::NoteTemplate.text([ "Patient |PATIENT NAME|", "Age |PATIENT AGE|" ], dfn: DFN, visit_string: VSTR)
    assert_equal [ DFN, VSTR, { [ 1, 0 ] => "Patient |PATIENT NAME|", [ 2, 0 ] => "Age |PATIENT AGE|" } ],
                 params_sent_to("TIU TEMPLATE GETTEXT")
    assert_equal "Patient DEMO,PATIENT ONE\nAge 25", text
  end

  # RESULT(REF,DFN,ORID,ID)^ORWOR (ORWOR.m:29-34): ORDERS^ORCXPND1 reads ID
  # as the file 100 IEN (ORCXPND1.m:91); DFN builds ORVP.
  def test_order_result_sends_dfn_then_order_ien_twice
    RpmsRpc::Order.result(DFN, "1")
    assert_equal [ DFN, "1", "1" ], params_sent_to("ORWOR RESULT")
  end

  # SYMPTOMS(Y,FROM,DIR)^ORWDAL32 (ORWDAL32.m:61-64): DIR is the $O
  # direction; 1 walks forward from FROM.
  def test_symptom_search_sends_from_and_direction
    refute_empty RpmsRpc::Symptom.search("COUGH")
    assert_equal [ "COUGH", "1" ], params_sent_to("ORWDAL32 SYMPTOMS")
  end

  # TEMPLATE(DATA,DFN,VSTR,METRIC)^BEHOVM (BEHOVM.m:57): a patient and a
  # visit string, not a location IEN. METRIC is read as $G(METRIC,-1)
  # (QUERY^BEHOVM: BEHOVM.m:95): -1 each vital's default units, 0 US,
  # 1 metric.
  def test_vital_template_sends_dfn_visit_string_and_metric
    refute_empty RpmsRpc::Vital.template(DFN, VSTR)
    assert_equal [ DFN, VSTR, "-1" ], params_sent_to("BEHOVM TEMPLATE")

    @client.calls.clear
    refute_empty RpmsRpc::Vital.template(DFN, VSTR, metric: 1)
    assert_equal [ DFN, VSTR, "1" ], params_sent_to("BEHOVM TEMPLATE")
  end

  # Each template row is VCTL^VTYP^NAME^ABBREV^UNITS^LOW^HIGH^PCTILE^QUALIFIERS^SD
  # (QUERY^BEHOVM: BEHOVM.m:110). The build's own rows say so: O2 SATURATION
  # is control 344 and measurement type 22, so piece 2 is no display order;
  # WEIGHT keeps 3 decimal places and the others 2; PAIN has no qualifiers
  # (rpms-rpc#221).
  def test_vital_template_rows_are_control_type_units_range_and_decimal_places
    rows = RpmsRpc::Vital.template(DFN, VSTR)

    o2 = rows.find { |r| r[:abbreviation] == "O2" }
    assert_equal({ ien: 344, measurement_type_ien: 22, name: "O2 SATURATION", abbreviation: "O2", units: "%",
                   low: nil, high: nil, percentile_rpc: nil, has_qualifiers: true, decimal_places: 2 }, o2)
    bp = rows.find { |r| r[:abbreviation] == "BP" }
    assert_equal [ "mmHg", "90", "150" ], bp.values_at(:units, :low, :high)
    weight = rows.find { |r| r[:abbreviation] == "WT" }
    assert_equal [ "BEHOVM PCTILE", 3 ], weight.values_at(:percentile_rpc, :decimal_places)
    refute rows.find { |r| r[:abbreviation] == "PA" }[:has_qualifiers]
  end

  # PTINFO(DATA,DFN,SLCT)^BEHOPTCX (BEHOPTCX.m:7), GETBDP(RET,DFN)^BEHOPTPC
  # (BEHOPTPC.m:73), CWAD(Y,DFN)^ORWPT (ORWPT.m). The fetch frames already
  # carried the DFN; the frames that died were the capability probe's, which
  # sent NO parameters. Every frame for these three RPCs now carries a DFN.
  def test_brief_header_never_sends_a_beho_frame_without_a_dfn
    RpmsRpc::Patient.brief_header(DFN)

    beho = calls.select { |c| c[:rpc].start_with?("BEHO") }
    refute_empty beho
    beho.each do |call|
      assert_match(/\A\d+\z/, call[:params].first.to_s,
                   "#{call[:rpc]} frame has no DFN in P1: #{call[:params].inspect}")
    end
    assert_equal [ DFN ], params_sent_to("ORWPT CWAD")
    refute calls.any? { |c| c[:rpc] == "BEHOCACV CWAD" }
  end

  # SRCHREF^BMCRPC1(RSLT,PATIENT,REFPRVDR,STRTDATE,ENDDATE,RECNMBR,STATUS)
  # (BMCRPC1.m:9) reads +RECNMBR without $G (BMCRPC1.m:32): a DFN-only frame
  # died live with LVUNDEF RECNMBR (#210). The live proof is
  # test/live/referral_search_live_test.rb.
  def test_referral_for_patient_sends_all_six_formals
    RpmsRpc::Referral.for_patient(DFN)
    assert_equal [ DFN, "", "", "", "", "" ], params_sent_to("BMC SEARCH REFERRAL")
  end
end
