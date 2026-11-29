# frozen_string_literal: true

require "minitest/autorun"
require "date"
require "rpms_rpc/mappings"

class RpmsRpc::MappingsTest < Minitest::Test
  # -- ORWPT SELECT ----------------------------------------------------------

  def test_patient_select_parses_full_response
    m = RpmsRpc::DataMapper[:patient_select]
    result = m.parse_one("DOE,JOHN^M^2800115^111223333^^^^^^^^^^^45", extras: { dfn: 1 })

    assert_equal 1, result[:dfn]
    assert_equal "DOE,JOHN", result[:name]
    assert_equal "M", result[:sex]
    assert_equal Date.new(1980, 1, 15), result[:dob]
    assert_equal "111223333", result[:ssn]
    assert_equal 45, result[:age]
  end

  # ORWPT ID INFO (:patient_id_info) has no parse test here: its layout is
  # proven live against the pinned build in test/live/patient_live_test.rb
  # (ADR 0009, #191), not against a reply written by hand.

  # -- ORWPT LIST ALL --------------------------------------------------------

  # A row as LISTALL^ORWPT sets it: DFN^NAME^^^^NAME. It carries no sex and no
  # date of birth, so a row is the DFN and the name and nothing else (#352).
  def test_patient_list
    results = RpmsRpc::DataMapper[:patient_list].parse_many(
      [ "3^MOUSE,MICKEY M^^^^MOUSE,MICKEY M", "4^DEMO,PATIENT ONE^^^^DEMO,PATIENT ONE" ]
    )

    assert_equal [ { dfn: 3, name: "MOUSE,MICKEY M" }, { dfn: 4, name: "DEMO,PATIENT ONE" } ], results
  end

  # -- ORWPT FULLSSN ---------------------------------------------------------

  def test_patient_ssn
    # Live shape: DFN^NAME^DOB(fileman)^SSN
    result = RpmsRpc::DataMapper[:patient_ssn].parse_one("42^DOE,JOHN^2800115^111223333")
    assert_equal 42, result[:dfn]
    assert_equal "DOE,JOHN", result[:name]
    assert_equal Date.new(1980, 1, 15), result[:dob]
    assert_equal "111223333", result[:ssn]
  end

  # -- ORWPT APPTLST ---------------------------------------------------------

  def test_patient_appointments
    results = RpmsRpc::DataMapper[:patient_appointments].parse_many([ "3260415.1000^1^Primary Care^KEPT" ])
    assert_equal 1, results.size
    assert_equal "Primary Care", results[0][:location]
    assert_equal "KEPT", results[0][:status]
  end

  # -- ORQQAL LIST -----------------------------------------------------------

  def test_allergy_list
    # LIST^ORQQAL wire: ien^agent^severity^signs (ORQQAL.m:8,14,18-21)
    results = RpmsRpc::DataMapper[:allergy_list].parse_many([ "667^PENICILLIN^MODERATE^RASH", "668^ASPIRIN^SEVERE^HIVES" ])
    assert_equal 2, results.size
    assert_equal "PENICILLIN", results[0][:allergen]
    assert_equal "RASH", results[0][:signs]
    assert_equal "SEVERE", results[1][:severity]
  end

  # -- ORQQPL LIST -----------------------------------------------------------

  # Verified wire shape (LIST^ORQQPL: ORQQPL.m:3-18, reshuffling the
  # LIST^GMPLUTL3 row — GMPLUTL3.m:76-124):
  #   IEN[1]^NARRATIVE[2]^STATUS[3]^ICD[4]^ONSET[5]^LAST MODIFIED[6]^
  #   SC[7]^SPEXP[8]^TRANSCRIBED[9]^PRIORITY[10]^^DETAIL[12]
  # The prior declaration put STATUS at piece 2 and DESCRIPTION at piece 3
  # (swapped), and invented RECORDED DATE / PROVIDER DUZ at pieces 6-7
  # (really LAST MODIFIED and SERVICE CONNECTED) — same fabrication class
  # as the old ORQQVI mapping.
  def test_problem_list
    result = RpmsRpc::DataMapper[:problem_list].parse_many(
      [ "123^Type 2 diabetes mellitus^A^E11.9^3200101^3250301^NSC^^^*^^10" ]
    ).first
    assert_equal "123", result[:ien]
    assert_equal "Type 2 diabetes mellitus", result[:description]
    assert_equal "A", result[:status]
    assert_equal "E11.9", result[:icd_code]
    assert_equal Date.new(2020, 1, 1), result[:onset_date]
    assert_equal Date.new(2025, 3, 1), result[:last_modified]
    assert_equal "NSC", result[:service_connected]
    assert_equal "*", result[:priority]
  end

  # A real INACTIVE row must parse status "I" at piece 3 — under the old
  # swapped mapping :status got the narrative text and downstream FHIR
  # mappers defaulted the unrecognized value to "active".
  def test_problem_list_inactive_row_carries_status_i
    result = RpmsRpc::DataMapper[:problem_list].parse_many(
      [ "456^Sprain of ankle^I^S93.401A^3180601^3180615^^^^^^10" ]
    ).first
    assert_equal "I", result[:status]
    assert_equal "Sprain of ankle", result[:description]
    assert_equal "S93.401A", result[:icd_code]
  end

  # ORQQPL.m:15-16 inactive-ICD branch (#224 round-3 SPEC): inactive_icd follows
  # piece 13 "#" alone, not "Invalid Code" text in piece 4. Replaces round-2 pin
  # that also required piece 9 "#".
  def test_problem_list_inactive_icd_follows_markers_not_error_text
    mapper = RpmsRpc::DataMapper[:problem_list]

    with_real_inactive_code =
      mapper.parse_many([ "3^Diabetes^A^250.00^3230410^3261012^^^#^^^ORQQPL DETAIL^#" ]).first
    assert_equal true, with_real_inactive_code[:inactive_icd]
    assert_equal "250.00", with_real_inactive_code[:icd_code], "a retired code is kept, flagged inactive (#532)"
    assert_nil with_real_inactive_code[:transcribed]

    error_no_markers =
      mapper.parse_many(
        [ "1^Essential hypertension^A^Invalid Code (not found in the ICD-9-CM system)^3240905^3261012^^^^^" ]
      ).first
    refute error_no_markers[:inactive_icd]
    assert_nil error_no_markers[:icd_code]

    active =
      mapper.parse_many([ "10^Hypertension^A^401.9^3240905^3261012^NSC^^N^^^ORQQPL DETAIL^" ]).first
    assert_equal "401.9", active[:icd_code]
    assert_equal "N", active[:transcribed]
    refute active[:inactive_icd]
  end

  # The code-shape guard on piece 4: only an ICD-9-CM or ICD-10-CM shaped value is an
  # icd_code. The error texts $$ICDDX leaves there, and near misses, map to nil.
  # Synthetic rows, because the seed holds only a few of these shapes.
  def test_problem_list_icd_code_is_only_a_code_shaped_piece_four
    mapper = RpmsRpc::DataMapper[:problem_list]
    row = ->(piece4) { mapper.parse_one("99^Hypertension^A^#{piece4}^3200101^3250301^^^^^") }

    [ "Invalid Code (not found in the ICD-9-CM system)", "Code not found", "NO SUCH ENTRY", "-1",
      "UNKNOWN CODE (not on file)", "", "000", "E849.00", "E11.", "i10" ].each do |piece4|
      parsed = row.call(piece4)
      assert_nil parsed[:icd_code], "piece 4 #{piece4.inspect} is not an icd_code"
      refute parsed[:inactive_icd], "piece 4 #{piece4.inspect} without the '#' marker is not inactive"
    end
    %w[I10 E11.65 Z79.4 250.00 V45.81 E849.0 401.9 S72.001A M54.50 T38.0X5A U07.1].each do |code|
      parsed = row.call(code)
      assert_equal code, parsed[:icd_code]
      refute parsed[:inactive_icd]
    end
    assert_equal "I10", row.call(" I10 ")[:icd_code], "surrounding whitespace is stripped"
  end

  # -- ORQQVI VITALS ---------------------------------------------------------

  # The registered "ORQQVI VITALS" RPC dispatches to FASTVIT^ORQQVI
  # (.broker_dumps_8994_20260607.txt:565 "ORQQVI VITALS^FASTVIT^ORQQVI"),
  # whose rows are "vital measurement ien^vital type^rate^date/time taken"
  # (header ORQQVI.m:66-67; row construction ORQQVI.m:113/179) — VALUE at
  # piece 3, DATETIME at piece 4. A prior revision declared
  # IEN^TYPE^DATETIME^VALUE, the shape of a DIFFERENT RPC ("ORQQVI VITALS
  # FOR DATE RANGE" → VITALS^ORQQVI — dump line 795): it had been verified
  # against the wrong routine tag, swapping value and date.
  def test_vitals_parses_real_fastvit_row
    # IHS-branch FASTVIT row (MSR^ORQQVI: ORQQVI.m:179-186): a temperature
    # with display piece, metric conversion, and a qualifier at piece 7.
    results = RpmsRpc::DataMapper[:vitals].parse_many(
      [ "5001^TMP^98.6^3260401.0915^98.6 F^(37.0 C)^ORAL" ]
    )
    assert_equal 5001, results[0][:measurement_ien]
    assert_equal "TMP", results[0][:type]
    assert_equal "98.6", results[0][:value]
    assert_equal Time.new(2026, 4, 1, 9, 15, 0), results[0][:recorded_date]
    assert_equal "98.6 F", results[0][:display]
    assert_equal "(37.0 C)", results[0][:metric_display]
    assert_equal "ORAL", results[0][:qualifiers]
  end

  # The swap regression pinned: under the old IEN^TYPE^DATETIME^VALUE
  # declaration a real FASTVIT BP row fed "120/80" into :recorded_date and
  # the FileMan datetime into :value. The corrected mapping must put each
  # where FASTVIT actually emits it.
  def test_vitals_fastvit_value_and_date_are_not_swapped
    row = RpmsRpc::DataMapper[:vitals].parse_one("5002^BP^120/80^3260401.0915^120/80")
    assert_equal "120/80", row[:value]
    assert_equal Time.new(2026, 4, 1, 9, 15, 0), row[:recorded_date]
  end

  # -- ORQQVI VITALS FOR DATE RANGE ------------------------------------------

  # VITALS^ORQQVI (.broker_dumps_8994_20260607.txt:795) — full history in
  # range, GMRV #120.5 only: "vital measurement ien^vital type^date/time
  # taken^rate" (header ORQQVI.m:6, row ORQQVI.m:23) — DATETIME at piece 3,
  # VALUE at piece 4 (the reverse of FASTVIT).
  def test_vitals_for_date_range
    row = RpmsRpc::DataMapper[:vitals_for_date_range].parse_one("77^BP^3260401.0915^120/80")
    assert_equal 77, row[:measurement_ien]
    assert_equal "BP", row[:type]
    assert_equal Time.new(2026, 4, 1, 9, 15, 0), row[:recorded_date]
    assert_equal "120/80", row[:value]
  end

  # Its sentinel "^No vitals found." (ORQQVI.m:24) never parses as data —
  # main's sentinel guard (#218) drops the row outright, which is stronger
  # than the "parses with an empty IEN" this test originally asserted.
  def test_vitals_for_date_range_sentinel_is_not_data
    assert_nil RpmsRpc::DataMapper[:vitals_for_date_range].parse_one("^No vitals found.")
  end

  # -- BEHOENCX FETCH — ONE mapping for the RPC (#211/#213) -------------------

  def test_encounter_fetch_parses_the_fetch_reply
    # LOCNAME^LOCABBR^ROOMBED^PROVIEN^PROVNAME^VISITIEN^VISITID^LOCKED^ERRORTXT
    # (FETCH^BEHOENCX: BEHOENCX.m:30-31, 41-46; proven live in
    # test/live/encounter_visit_live_test.rb)
    result = RpmsRpc::DataMapper[:encounter_fetch].parse_one(
      "EXAMPLE CLINIC^EXC^101-A^42^PROVIDER,TEST^2090070^5000.1^0^"
    )
    assert_equal "EXAMPLE CLINIC", result[:location_name]
    assert_equal "EXC", result[:location_abbrev]
    assert_equal "101-A", result[:room_bed]
    assert_equal 42, result[:provider_ien]
    assert_equal "PROVIDER,TEST", result[:provider_name]
    assert_equal 2090070, result[:visit_ien]
    assert_equal "5000.1", result[:visit_id]
    assert_equal false, result[:locked]
    assert_nil result[:error]
    # Piece 4 is the PROVIDER ien (BEHOENCX.m:43) and piece 7 the VISIT ID
    # (BEHOENCX.m:45) — the labels the old :encounter_fetch put there.
    refute result.key?(:location_ien)
    refute result.key?(:ward)
  end

  def test_encounter_fetch_parses_the_error_reply
    # IEN'>0 leaves pieces 6-8 empty and puts the error text in piece 9
    # (FETCH^BEHOENCX: BEHOENCX.m:46)
    result = RpmsRpc::DataMapper[:encounter_fetch].parse_one(
      "EXAMPLE CLINIC^EXC^^42^PROVIDER,TEST^^^^Visit not created"
    )
    assert_nil result[:visit_ien]
    assert_equal "Visit not created", result[:error]
  end

  def test_the_get_or_create_duplicate_of_the_fetch_mapping_is_gone
    refute RpmsRpc::DataMapper.respond_to?(:encounter_get_or_create),
           "BEHOENCX FETCH has one mapping, :encounter_fetch"
  end

  def test_ddr_lock_unlock_node_scalar
    # DDROK: "1" locked / "0" lock timed out (LOCKC^DDR1: DDR1.m:18-27)
    assert_equal true, RpmsRpc::DataMapper[:ddr_lock_unlock_node].parse_scalar("1")
    assert_equal false, RpmsRpc::DataMapper[:ddr_lock_unlock_node].parse_scalar("0")
  end

  # -- ORWU USERINFO ---------------------------------------------------------

  def test_practitioner_info
    # Live shape from staging (DUZ=1 PROVIDER,TEST). 25 caret pieces;
    # only positions [0]=duz, [1]=name, [2]=user_class, [12]=domain,
    # [23]=site_ien have verified semantics.
    result = RpmsRpc::DataMapper[:practitioner_info].parse_one(
      "1^PROVIDER,TEST^3^1^1^5^0^99999^20^1^1^5^DEMO.IHS.GOV^0^180^^^^0^0^^1^0^8904^"
    )
    assert_equal 1, result[:duz]
    assert_equal "PROVIDER,TEST", result[:name]
    assert_equal 3, result[:user_class]
    assert_equal "DEMO.IHS.GOV", result[:kernel_domain]
    assert_equal 8904, result[:site_ien]
  end

  # -- ORWU NEWPERS ----------------------------------------------------------

  def test_practitioner_list
    # ORWU NEWPERS lines are IEN^NAME on staging. IEN is kept as :string
    # because FileMan permits fractional IENs (e.g., ".5" for Postmaster)
    # that :integer coercion would collapse to 0.
    results = RpmsRpc::DataMapper[:practitioner_list].parse_many(
      [ "101^MARTINEZ,SARAH", "102^CHEN,JAMES", ".5^Postmaster" ]
    )
    assert_equal 3, results.size
    assert_equal "101", results[0][:ien]
    assert_equal "MARTINEZ,SARAH", results[0][:name]
    assert_equal "CHEN,JAMES", results[1][:name]
    assert_equal ".5", results[2][:ien]
    assert_nil results[0][:title]
  end

  def test_user_management_user_list
    results = RpmsRpc::DataMapper[:user_management_user_list].parse_many(
      [ "101^MARTINEZ,SARAH", "102^CHEN,JAMES", ".6^Shared,Mail" ]
    )
    assert_equal 3, results.size
    assert_equal "101", results[0][:duz]
    assert_equal "MARTINEZ,SARAH", results[0][:name]
    assert_equal "CHEN,JAMES", results[1][:name]
    assert_equal ".6", results[2][:duz]
    assert_nil results[0][:title]
  end

  # -- ORQQPS LIST -----------------------------------------------------------

  # Verified wire shape (LIST^ORQQPS: ORQQPS.m:4-55, header ORQQPS.m:5
  # "id^nameform^stop date^route^schedule/infusion rate^refills
  # remaining"; outpatient row ORQQPS.m:47). The prior fixture
  # (IEN^DRUG_NAME^SIG^STATUS^LAST_FILL^REFILLS^PROVIDER) was fabricated —
  # no SIG/STATUS/PROVIDER piece exists on this wire.
  def test_medication_list_parses_real_orqqps_row
    result = RpmsRpc::DataMapper[:medication_list].parse_many(
      [ "403R;O^METFORMIN 500MG TAB^3270101^PO^BID^3" ]
    ).first
    assert_equal "403R;O", result[:id]
    assert_equal "METFORMIN 500MG TAB", result[:name]
    assert_equal Date.new(2027, 1, 1), result[:stop_date]
    assert_equal "PO", result[:route]
    assert_equal "BID", result[:schedule]
    assert_equal 3, result[:refills]
  end

  # IV rows carry the infusion rate in the schedule position and no
  # refills piece (ORQQPS.m:32).
  def test_medication_list_iv_row_has_no_refills
    result = RpmsRpc::DataMapper[:medication_list].parse_many(
      [ "12V;I^AMPICILLIN 1GM in 0.9% NS 100 ML^3260901^IV^125 ml/hr" ]
    ).first
    assert_equal "12V;I", result[:id]
    assert_equal "125 ml/hr", result[:schedule]
    assert_nil result[:refills]
  end

  # Its sentinel "^No medications found." (ORQQPS.m:53) never parses as data
  # — the sentinel guard (#218) drops the row outright.
  def test_medication_list_sentinel_is_not_data
    assert_nil RpmsRpc::DataMapper[:medication_list].parse_one("^No medications found.")
  end

  # -- XUS GET USER INFO -----------------------------------------------------

  def test_user_info
    # XUS GET USER INFO is line-based: one value per response line, not
    # caret-delimited — USERINFO^XUSRB2's RET() array (XUSRB2.m:25-35).
    # Lines 4-6 are title, service/section and language; line 7 is DTIME.
    result = RpmsRpc::DataMapper[:user_info].parse_lines(
      [ "101", "PROVIDER,TEST", "Adam Adam", "7819^DEMO IHS CLINIC^8904", "", "", "", "30" ]
    )
    assert_equal 101, result[:duz]
    assert_equal "PROVIDER,TEST", result[:name]
    assert_equal "Adam Adam", result[:display_name]
    assert_equal "7819^DEMO IHS CLINIC^8904", result[:current_site]
    assert_equal 30, result[:dtime]
    refute result.key?(:user_class_ien), "line 7 is DTIME (XUSRB2.m:35), not a user-class pointer"
  end

  # -- Scalar RPCs -----------------------------------------------------------

  def test_patient_deceased_scalar
    m = RpmsRpc::DataMapper[:patient_deceased]
    assert_equal Date.new(2025, 3, 15), m.parse_scalar("3250315")
    assert_nil m.parse_scalar("0")
  end

  def test_patient_sensitive_scalar
    m = RpmsRpc::DataMapper[:patient_sensitive]
    assert_equal true, m.parse_scalar("1")
    assert_equal false, m.parse_scalar("0")
  end

  def test_user_has_key_scalar
    m = RpmsRpc::DataMapper[:user_has_key]
    assert_equal true, m.parse_scalar("1")
  end

  def test_person_has_key_is_orwu_nphaskey
    assert_equal "ORWU NPHASKEY", RpmsRpc::DataMapper[:person_has_key].rpc_name
  end

  # -- Line-based RPCs -------------------------------------------------------

  # The reply array is VALIDAV^XUSRB's own (XUSRB.m:9-11, :16, :40, :85-87):
  #   RET(0)=DUZ  RET(1)=XUM  RET(2)=VCCH  RET(3)=message  RET(4)=0
  #   RET(5)=post-sign-on message COUNT  RET(5+n)=the message lines
  # RET(5) is 0 at entry (:16) and only ever reassigned as a line count in
  # POST (:86), zeroed again when $$SHOWPOST says not to display it (:87).
  # Nothing on this wire is a user class.
  def test_av_code_line_based
    m = RpmsRpc::DataMapper[:av_code]
    result = m.parse_lines([ "101", "0", "0", "Welcome to RPMS", "0", "0" ])
    assert_equal 101, result[:duz]
    # error_code stays RAW: the facade requires it numeric before converting
    # (" ".to_i == 0 would otherwise read a blank line as a zero-error success)
    assert_equal "0", result[:error_code]
    assert_equal 0, result[:verify_needs_change]
    assert_equal "Welcome to RPMS", result[:message]
    assert_equal 0, result[:post_signon_message_count]
    refute result.key?(:user_class), "VALIDAV returns no user class on any line"
  end

  def test_av_code_line_5_counts_the_post_signon_message_lines
    m = RpmsRpc::DataMapper[:av_code]
    result = m.parse_lines([ "101", "0", "0", "", "0", "2", "Welcome.", "Scheduled downtime tonight." ])
    assert_equal 2, result[:post_signon_message_count]
  end

  def test_av_code_failure
    m = RpmsRpc::DataMapper[:av_code]
    result = m.parse_lines([ "0", "1", "0", "Not a valid ACCESS CODE/VERIFY CODE pair.", "", "" ])
    assert_equal 0, result[:duz]
    assert_equal "1", result[:error_code]
    assert_equal "Not a valid ACCESS CODE/VERIFY CODE pair.", result[:message]
  end

  def test_cvc_verify_line_based
    m = RpmsRpc::DataMapper[:cvc_verify]
    result = m.parse_lines([ "0" ])
    assert_equal 0, result[:result_code]
  end

  # -- Text blob RPCs --------------------------------------------------------

  def test_report_text_blob
    m = RpmsRpc::DataMapper[:report_text]
    text = m.parse_text([ "Patient: DOE,JOHN", "Date: 2025-03-15", "Vitals normal." ])
    assert_equal "Patient: DOE,JOHN\nDate: 2025-03-15\nVitals normal.", text
  end

  # -- ORQQPXRM REMINDERS APPLICABLE (#238) ----------------------------------
  # AVAL^PXRMRPCA row (PXRMRPCA.m:76):
  # IEN^PRINT NAME^DUE DATE^LAST DONE^PRIORITY^DUE FLAG^DIALOG^^^^DIALOG WIPE

  def test_reminders_applicable_binds_the_evaluation_rpc
    assert_equal "ORQQPXRM REMINDERS APPLICABLE", RpmsRpc::DataMapper[:reminders_applicable].rpc_name
  end

  def test_reminders_applicable_parses_the_aval_row_in_routine_order
    result = RpmsRpc::DataMapper[:reminders_applicable].parse_many(
      [ "1001^Diabetic Foot Exam^3261016^3251016.143^1^1^1^^^^1" ]
    ).first

    assert_equal 1001, result[:ien]
    assert_equal "Diabetic Foot Exam", result[:print_name]
    assert_equal "3261016", result[:due_date], "due-date piece stays raw so DUE NOW / CNBD survive"
    assert_equal Date.new(2025, 10, 16), result[:last_done]
    assert_equal 1, result[:priority]
    assert_equal 1, result[:due_flag]
    assert_equal true, result[:dialog]
    assert_equal true, result[:dialog_wipe]
  end

  def test_reminders_applicable_keeps_the_due_now_sentinel
    result = RpmsRpc::DataMapper[:reminders_applicable].parse_many(
      [ "1002^Influenza Vaccine^DUE NOW^^2^1^0^^^^0" ]
    ).first

    assert_equal "DUE NOW", result[:due_date]
    assert_nil result[:last_done]
  end

  def test_no_mapping_reads_reminders_from_the_triage_summary
    refute RpmsRpc::DataMapper.respond_to?(:reminder_summary),
           ":reminder_summary scraped BGOTRG GETSUM, which carries no reminder data (BGOTRG.m:27-158)"
  end

  # -- PHR RPCs --------------------------------------------------------------

  def test_immunization_count
    result = RpmsRpc::DataMapper[:immunization_count].parse_one("5^2")

    assert_equal 5, result[:total]
    assert_equal 2, result[:reconciled]
  end


  # -- RPC names verified against staging file 8994 (2026-06-07) -------------
  # BMC v4.0*13 registers the CHS/PRC referral RPCs with English-name NAMEs;
  # the old BMCRPC* tags appear only as routine entry points. The gem
  # previously declared NAME = routine+tag, which never matched the real
  # broker.

  def test_referral_search_uses_broker_rpc_name
    assert_equal "BMC SEARCH REFERRAL", RpmsRpc::DataMapper[:referral_search].rpc_name
  end

  def test_referral_detail_uses_broker_rpc_name
    assert_equal "BMC GET REFERRAL", RpmsRpc::DataMapper[:referral_detail].rpc_name
  end

  def test_bmc_referral_workflow_rpc_names_are_registered
    expected = {
      bmc_add_c32_print_log: "BMC ADD C32 PRINT LOG",
      bmc_add_referral: "BMC ADD REFERRAL",
      bmc_check_year_site_param: "BMC CHK YEAR SITE PARAM",
      bmc_consultation_status_update: "BMC CONSULTATION STATUS UPDATE",
      bmc_purpose_of_referral_list: "BMC GET PURPOSE OF REF API",
      bmc_rcis_template_detail: "BMC GET RCIS TEMPLATE DETAIL",
      bmc_rcis_template_list: "BMC GET RCIS TEMPLATE LIST",
      bmc_reference_data: "BMC GET REFERENCE DATA",
      bmc_users_providers: "BMC GET USERS/PROVIDERS",
      bmc_health_summary_type: "BMC HEALTH SUMMARY TYPE",
      bmc_patient_eligibility_status: "BMC PATIENT ELIGIBILITY STATUS",
      bmc_patient_face_sheet: "BMC PATIENT FACE SHEET",
      bmc_patient_health_summary: "BMC PATIENT HEALTH SUMMARY",
      bmc_print_referral: "BMC PRINT REFERRAL",
      bmc_providers: "BMC PROVIDERS",
      bmc_referral_status_update: "BMC REFERRAL STATUS UPDATE",
      bmc_search_referred_to: "BMC SEARCH REFERRED TO",
      bmc_update_referral: "BMC UPDATE REFERRAL"
    }

    expected.each do |mapping, rpc_name|
      assert_equal rpc_name, RpmsRpc::DataMapper[mapping].rpc_name
    end
  end

  # -- Registry completeness -------------------------------------------------

  def test_all_expected_mappings_registered
    expected = %i[
      patient_select patient_id_info patient_list patient_ssn
      patient_appointments allergy_list problem_list vitals
      encounter_visit encounter_visit_list encounter_fetch encounter_chkvisit
      patient_pov_list
      vitals_for_date_range
      ddr_lister ddr_lock_unlock_node ddr_gets_entry_data
      ddr_filer ddr_validator
      practitioner_info practitioner_list practitioner_roles user_management_user_list
      medication_list medication_active
      referral_search
      user_info reminders_list
      reminder_detail patient_deceased patient_sensitive user_has_key person_has_key
      signon_setup av_code cvc_verify
      report_text
      medication_detail referral_detail
      ccd_document ccd_referral immunization_count
      phr_access
      bmc_add_c32_print_log bmc_add_referral
      bmc_check_year_site_param bmc_consultation_status_update
      bmc_purpose_of_referral_list bmc_rcis_template_detail bmc_rcis_template_list
      bmc_reference_data bmc_users_providers bmc_health_summary_type
      bmc_patient_eligibility_status bmc_patient_face_sheet bmc_patient_health_summary
      bmc_print_referral bmc_providers bmc_referral_status_update
      bmc_search_referred_to bmc_update_referral
      problem_audit_history problem_check_duplicate
      problem_clinic_filter_list problem_clinic_search
      problem_detail problem_edit_load
      problem_init_patient problem_init_user problem_comments problem_lex_search
      problem_problem_list problem_provider_filter_list problem_provider_list
      problem_save_view problem_service_filter_list
      problem_service_search problem_user_categories
      problem_user_list
    ]

    expected.each do |name|
      assert RpmsRpc::DataMapper[name], "Missing mapping: #{name}"
    end
  end
end
