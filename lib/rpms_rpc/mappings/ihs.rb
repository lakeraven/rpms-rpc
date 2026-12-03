# frozen_string_literal: true

require_relative "../data_mapper"

# IHS/RPMS-specific RPC response mappings (B* namespaces, CIAV*).
# These exist only on RPMS installs and stay in rpms-rpc after the
# vista-rpc extraction; registers into the same DataMapper registry as
# mappings/stock_vista.rb. Loaded via `require "rpms_rpc/mappings"` —
# see ../mappings.rb.
module RpmsRpc
  module Mappings
    # The broker option the VueCentric-only RPCs are registered in, and in no
    # other (ADR 0011). Their mappings bind it themselves (DataMapper's
    # `context`), so they run whichever option the session has bound.
    VUECENTRIC = "CIAV VUECENTRIC"

    # ========================================================================
    # PATIENT (BEHOPT*, BEHOVM*)
    # ========================================================================

    # BEHOPTCX PTINFO — broad patient identity bundle for chart banner
    # Format: NAME^SEX^DOB^SSN^^^^^^^MRN^^^^^^DESIGNATED_TEAM^PRIMARY_PROVIDER^^
    # Piece 9 is $$ISSENS^BEHOPTCX (BEHOPTCX.m:15, :82-85): PTSEC^DGSEC4's result
    # code for the signed-on user, 0 when no sensitive-record action is needed,
    # 1 to 4 when the warning (2: warning, OK and DG SECURITY LOG entry) or a
    # refusal applies.
    DataMapper.define(:patient_ptinfo) do |m|
      m.rpc "BEHOPTCX PTINFO"
      m.field 0,  :name
      m.field 1,  :sex
      m.field 2,  :dob_raw
      m.field 3,  :ssn
      m.field 8,  :sensitive_code, :integer
      m.field 10, :mrn
      m.field 16, :designated_team
      m.field 17, :primary_provider
    end

    # VueCentric's patient selection (BEHOPTPL, IHS EHR): each lists active
    # patients (ISACTIVE^BEHOPTCX) as DFN^NAME^... . LISTALL pages the
    # division's name index from FROM; LOOKUP reads the last four of the SSN
    # (BS), the last-name initial plus last four (BS5) or the full SSN; HRNLKP
    # the health record numbers at the user's division (^AUPNPAT("D")); DOBLKP
    # the date of birth ("B" + a date ^%DT reads). Only the DFN and name are
    # kept: LOOKUP's third piece is a masked SSN and the others' an HRN and DOB.
    { patient_selection_names: "BEHOPTPL LISTALL", patient_selection_ssn: "BEHOPTPL LOOKUP",
      patient_selection_hrn: "BEHOPTPL HRNLKP", patient_selection_dob: "BEHOPTPL DOBLKP" }.each do |key, rpc|
      DataMapper.define(key) do |m|
        m.rpc rpc
        m.context VUECENTRIC
        m.field 0, :dfn, :integer
        m.field 1, :name
      end
    end

    # BEHOPTPC GETBDP — one row per designated-provider category, alphabetical.
    # Format: LABEL^PROVIDER_NAME^PROVIDER_IEN^TITLE^DATE
    DataMapper.define(:patient_designated_provider) do |m|
      m.rpc "BEHOPTPC GETBDP"
      m.context VUECENTRIC
      m.field 0, :label
      m.field 1, :provider_name
      m.field 2, :provider_ien, :integer
      m.field 3, :title
      m.field 4, :date_raw
    end

    # BEHOVM TEMPLATE — one row per vital on the location's template, as
    # QUERY^BEHOVM builds it (BEHOVM.m:110):
    #   VCTL ^ VTYP ^ NAME ^ ABBREV ^ UNITS ^ LOW ^ HIGH ^ PCTILE_RPC ^ QUALIFIERS ^ SD
    # VCTL is the BEHOVM vital control (#90460.01) IEN; VTYP is the
    # measurement type found for its name (#9999999.07, or #120.51 on the
    # Vitals package), not a display order. UNITS ^ LOW ^ HIGH are the units
    # and normal range in the units asked for (UNITS^BEHOVM: BEHOVM.m:267-276);
    # a bound may carry decimals or be empty, so it stays a string.
    # PCTILE_RPC is "BEHOVM PCTILE" when the vital has percentile tables.
    # QUALIFIERS is 1 when the vital has qualifier categories (GETCATS^BEHOVM2).
    # SD is the number of decimal places the vital keeps (TYPEINFO^BEHOVM:
    # BEHOVM.m:215-216, 2 when the control entry leaves it empty).
    # Vital.template reads only the rows after the count header (#221).
    DataMapper.define(:vital_template) do |m|
      m.rpc "BEHOVM TEMPLATE"
      m.context VUECENTRIC
      m.field 0, :ien,                  :integer
      m.field 1, :measurement_type_ien, :integer
      m.field 2, :name
      m.field 3, :abbreviation
      m.field 4, :units
      m.field 5, :low
      m.field 6, :high
      m.field 7, :percentile_rpc
      m.field 8, :has_qualifiers,       :boolean
      m.field 9, :decimal_places,       :integer
    end

    # BEHOVM VALIDATE — server-side vital value validation (scalar)
    # VALIDATE(DATA,VCTL,METRIC,X): the value as it would be filed, or
    # "-1^<reason>" (BEHOVM.m:359-374).
    DataMapper.define(:vital_validate) do |m|
      m.rpc "BEHOVM VALIDATE"
      m.context VUECENTRIC
      m.scalar :validated_value
    end

    # BEHOVM LIST — LIST^BEHOVM(DATA,DFN,START,END,VITS,VSTR,METRIC,PTST,FSDATA)
    # (BEHOVM.m:6): the latest measurement of each vital on BEHOVM VITAL
    # LIST (QUERY^BEHOVM with RMAX 1), LISTX's row (BEHOVM.m:12-17):
    #   V MEASUREMENT IEN ^ NAME ^ ABBR ^ DATE/TIME ^ VALUE UNITS ^
    #   OTHER-SYSTEM VALUE UNITS ^ QUALIFIERS
    # Read by Vital.latest_by_type.
    DataMapper.define(:vital_latest_by_type) do |m|
      m.rpc "BEHOVM LIST"
      m.context VUECENTRIC
      m.field 0, :measurement_ien, :integer
    end

    # BEHOVM GRID — GRID^BEHOVM(DATA,DFN,START,END,RMAX,VITS,VSTR,METRIC,SD,
    # FSDATA,PTST) (BEHOVM.m:40): header VITALS^DATES^RESULTS, the vital rows
    # (VCTL^VTYP^NAME^ABBR^UNITS^LOW^HIGH^PCTILE RPC^HAS QUALIFIERS^SD,
    # QUERY^BEHOVM), the date rows (N^DATE) and the result rows (DATE N^
    # VITAL N^VALUE^FLAG^VIEN^QUALIFIERS, GRIDX BEHOVM.m:48-54). Read by
    # Vital.grid; the same layout BEHOVM TEMPLATE answers.
    DataMapper.define(:vital_grid) do |m|
      m.rpc "BEHOVM GRID"
      m.context VUECENTRIC
      m.field 0, :count, :integer
    end

    # BEHORXFN GETRXS — GETRXS^BEHORXFN(DATA,DFN,DAYS): the medication
    # profile from OCL^PSOORRL over the last DAYS (default 365), one header
    # per medication then its lines (ADDOUT):
    #   ~TYPE ^ OCL PIECES 1-12 ^ CHRONIC ^ START ^ RX # ^ PROVIDER ^ REASON ^
    #     DEA ^ LOCATION ^ INDICATION ^ DAW ^ NON-VA ^ NDC ^ RXNORM ^ STATE ^
    #     E-PHARMACY ^ DOSE SIG ^ PICKUP
    #   instruction lines, and "t"-prefixed comment and reason lines
    # Read by Medication.profile.
    DataMapper.define(:medication_profile) do |m|
      m.rpc "BEHORXFN GETRXS"
      m.context VUECENTRIC
      m.text_blob :profile_text
    end

    # BEHOLRCV LIST — LIST^BEHOLRCV(DATA,DFN) -> LIST^ORQOR1 for display
    # group LAB from T-(BEHOLRCV DATE RANGE) to T:
    #   ORDER IEN ^ ORDER TEXT (60) ^ START ^ STATUS NAME
    # "^No orders found." when none. Read by Lab.cover_sheet_orders.
    DataMapper.define(:lab_cover_sheet_orders) do |m|
      m.rpc "BEHOLRCV LIST"
      m.context VUECENTRIC
      m.field 0, :order_id
    end

    # BEHOVM SAVE — bulk vital save (scalar)
    # Returns "0" for success; non-zero/non-empty for error.
    DataMapper.define(:vital_save) do |m|
      m.rpc "BEHOVM SAVE"
      m.context VUECENTRIC
      m.scalar :result_code
    end

    # The invented placeholder RPC family that used to sit here is fully
    # removed (docs/rpcs.md, BHDPTRPC provenance notes). The paths it claimed
    # to cover run on verified RPCs instead:
    #   - tribal / service-unit reads → DDR GETS ENTRY DATA, DDR LISTER,
    #     DDR VALIDATOR over the real files (#9000001 IHS PATIENT, TRIBE
    #     #9999999.03, SERVICE UNIT #9999999.22) — RpmsRpc::Tribal
    #   - patient registration        → AGG ADD NEW PATIENT / AGG UPDATE
    #     PATIENT (AGGRPC) — RpmsRpc::Registration.register
    #   - patient update              → AGG UPDATE PATIENT per AG window,
    #     under AGG LOCK PATIENT (AGGRPC) — RpmsRpc::Registration.update
    #   - visit get-or-create         → BEHOENCX FETCH with the CREATE flag
    #     (:encounter_fetch below) — RpmsRpc::Encounter.create

    # BGOVMSR GET — every V MEASUREMENT on one visit (multi-line).
    # One INP param: "VISIT_IEN^FORMAT" — format 0 = one row per
    # measurement (GET^BGOVMSR: BGOVMSR.m:41-77):
    #   TYPE[1]^VALUE[2]^DATE_DISPLAY[3]^MEASUREMENT_IEN[4]^VISIT_IEN[5]^
    #   PROVIDER_NAME[6]^LOCKED[7]
    # TYPE is the ^AUTTMSR .01 abbreviation ("WT"); VALUE is the raw stored
    # ^AUPNVMSR 0-node piece 4 in US units — GET's own single-string branch
    # converts WT lb→kg, HT in→cm, TMP F→C (BGOVMSR.m:60-63). DATE_DISPLAY
    # is CDT display text ("JUN 07, 2026@14:30" — CDT^BGOVMSR:
    # BGOVMSR.m:79-86), not a FileMan date; the internal date rides fields
    # 1201/.07 of #9000010.01 (see Measurement.for_visit). NB: unlike the
    # BEHOVM query path (BLDXRF^BEHOVM drops rows with field 2 set),
    # GET^BGOVMSR does NOT filter entered-in-error rows — callers must
    # check the flag themselves.
    DataMapper.define(:visit_measurements) do |m|
      m.rpc "BGOVMSR GET"
      m.context VUECENTRIC
      m.field 0, :type
      m.field 1, :value
      m.field 2, :date_display
      m.field 3, :measurement_ien, :integer
      m.field 4, :visit_ien,       :integer
      m.field 5, :provider_name
      m.field 6, :locked,          :boolean
    end

    # BGOVMSR LAST — most recent V MEASUREMENT per type (multi-line).
    # One INP param: "DFN^TYPE_LIST^VISIT_IEN" — TYPE_LIST is ";"-separated
    # abbreviations, server default "HT;WT;TMP;BP;PU;RS;PA"; VISIT_IEN
    # restricts to one visit (LAST^BGOVMSR: BGOVMSR.m:3-35). Row format
    # (BGOVMSR.m:35):
    #   TYPE[1]^VALUE[2]^DATE_DISPLAY[3]^MEASUREMENT_IEN[4]^VISIT_IEN[5]^LOCKED[6]
    # Same caveats as :visit_measurements (US-unit raw value, display
    # date, no entered-in-error filter).
    DataMapper.define(:latest_measurements) do |m|
      m.rpc "BGOVMSR LAST"
      m.context VUECENTRIC
      m.field 0, :type
      m.field 1, :value
      m.field 2, :date_display
      m.field 3, :measurement_ien, :integer
      m.field 4, :visit_ien,       :integer
      m.field 5, :locked,          :boolean
    end

    # BEHOVM2 VUNITS — units + normal range for one vital type, keyed by
    # the type name/abbreviation (same ^BEHOVM(90460.01,"B",...) lookup
    # the production GETCATS^BEHOVM2 call path uses — BEHOVM.m QUERY
    # passes VABR). Reply: "US unit^LO^HI^Metric unit^LO^HI"
    # (VUNITS^BEHOVM2: BEHOVM2.m:186-196 → UNITS^BEHOVM). Unknown type →
    # empty reply (RET stays "").
    DataMapper.define(:vital_units) do |m|
      m.rpc "BEHOVM2 VUNITS"
      m.context VUECENTRIC
      m.field 0, :us_unit
      m.field 1, :us_low
      m.field 2, :us_high
      m.field 3, :metric_unit
      m.field 4, :metric_low
      m.field 5, :metric_high
    end

    # ========================================================================
    # SERVICE REQUESTS / REFERRALS (BMC*)
    # ========================================================================

    # BMC SEARCH REFERRAL — SRCHREF^BMCRPC1(RSLT,PATIENT,REFPRVDR,STRTDATE,
    # ENDDATE,RECNMBR,STATUS), one RCIS record per referral (#210). The line
    # is CRTMSG^BMCRPC4 with DETAIL=0 (BMCRPC4.m:60-61); its file-90001
    # values come from LIST^DIC (BMCRPC1.m:42), external unless noted.
    DataMapper.define(:referral_search) do |m|
      m.rpc "BMC SEARCH REFERRAL"
      m.rcis_record!
      m.field 0, :ien                                # REFIEN (BMCRPC4.m:15)
      m.field 1, :date, :external_date               # REFDATE, .01 (:16)
      m.field 2, :referral_number                    # REFNMBR, .02 (:17, " - C1" suffix :47)
      m.field 3, :patient_dfn, :integer              # PATIEN, .03 I (:19)
      m.field 4, :patient_name                       # PATNAME, .03 E or preferred name (:18,22)
      m.field 5, :hrn                                # PATHRN, 9000001.41 .02 (:24)
      m.field 6, :provider                           # RQSTPRV, .06 (:33)
      m.field 7, :facility                           # FCLTYRFT, .0999 (:34)
      m.field 8, :appointment_date                   # APPTDT, AVDOS^BMCRLU (:36)
      m.field 9, :status                             # REFSTATUS, .15 (:38)
      m.field 10, :purpose                           # REFPRPS, 1201 (:39)
      m.field 11, :denial_reason                     # DENLRSN, 1114 (:44)
      m.field 12, :chs_eligibility                   # CHSELIG, 9000001 1112 (:25)
      m.field 13, :va_eligibility                    # VAELIG, 2 1901 (:54)
      m.field 14, :scheduling_notes                  # SCHNOTES, 1301 (:45)
      m.field 15, :suffix                            # SUFFIX, 101 (:46)
      m.field 16, :c32_printed_by                    # C32DATA, 90001.6 .02 (:58)
      m.field 17, :c32_printed_date                  # C32DATA, 90001.6 .01 (:58)
      m.field 18, :c32_document_type                 # C32DATA, 90001.6 .04 (:58)
      m.field 19, :consultation_status               # REFCNST, 1306 (:41)
      m.field 20, :consultation_date                 # REFCNDT, 1307 (:42)
      m.field 21, :consulted_by                      # REFCNBY, 1308 (:43)
      m.field 22, :patient_dob                       # PATDOB, 2 .03 (:23)
      m.field 23, :primary_care_provider             # PCP, 9000001 .14 (:40)
      m.field 24, :acknowledged_date                 # ACKDATE, 90001.6 .03 (:59)
    end

    # BMC ADD C32 PRINT LOG — records health-summary print activity.
    DataMapper.define(:bmc_add_c32_print_log) do |m|
      m.rpc "BMC ADD C32 PRINT LOG"
      m.scalar :result
    end

    # BMC ADD REFERRAL — creates a primary CHS/RCIS referral.
    DataMapper.define(:bmc_add_referral) do |m|
      m.rpc "BMC ADD REFERRAL"
      m.scalar :result
    end

    # BMC CHK YEAR SITE PARAM — validates fiscal-year/site RCIS setup.
    DataMapper.define(:bmc_check_year_site_param) do |m|
      m.rpc "BMC CHK YEAR SITE PARAM"
      m.scalar :result
    end

    # BMC CONSULTATION STATUS UPDATE — updates the linked consultation status.
    DataMapper.define(:bmc_consultation_status_update) do |m|
      m.rpc "BMC CONSULTATION STATUS UPDATE"
      m.scalar :result
    end

    # BMC GET PURPOSE OF REF API — GTREFTYP^BMCRPC3: one node of RCIS records,
    # CONCEPT^DESCRIPTION^TERM joined by "~" (BMCRPC3.m:155-174);
    # Referral#purposes splits it with RcisWire.records (#877).
    DataMapper.define(:bmc_purpose_of_referral_list) do |m|
      m.rpc "BMC GET PURPOSE OF REF API"
      m.text_blob :purposes
    end

    # BMC GET RCIS TEMPLATE DETAIL — template detail text/lines.
    DataMapper.define(:bmc_rcis_template_detail) do |m|
      m.rpc "BMC GET RCIS TEMPLATE DETAIL"
      m.text_blob :detail
    end

    # BMC GET RCIS TEMPLATE LIST — GTTMPLST^BMCRPC3: "~`IEN^NAME~IEN^NAME..."
    # in one scalar (BMCRPC3.m:10-19); Referral#rcis_templates splits it (#877).
    DataMapper.define(:bmc_rcis_template_list) do |m|
      m.rpc "BMC GET RCIS TEMPLATE LIST"
      m.text_blob :templates
    end

    # BMC GET REFERENCE DATA — GETREFDT^BMCRPC1 via GTREFDT^BMCRPC5: five
    # nodes, each "~`" and then records joined by "~" (BMCRPC5.m:211-259);
    # Referral#reference_data names the sections (#877).
    DataMapper.define(:bmc_reference_data) do |m|
      m.rpc "BMC GET REFERENCE DATA"
      m.text_blob :reference_data
    end

    # BMC GET USERS/PROVIDERS — PROV^BMCRPC4(.Y,ISPROV): one node,
    # "-1^All~IEN^NAME~IEN^NAME~..." (BMCRPC4.m:136-141); Referral#users_providers
    # splits it with RcisWire.records.
    DataMapper.define(:bmc_users_providers) do |m|
      m.rpc "BMC GET USERS/PROVIDERS"
      m.text_blob :providers
    end

    # BMC HEALTH SUMMARY TYPE — HSLIST^BQIRHSR(DATA,FAKE) (#8994 names that
    # tag): a BMX typed header, I00010HEALTH_SUMMARY_TYPE^T00030HEALTH_SUMMARY_TYPE_NM,
    # then IEN^NAME per HEALTH SUMMARY TYPE (#9001015) entry (BQIRHSR.m:32-37).
    # There is no third column (#221).
    DataMapper.define(:bmc_health_summary_type) do |m|
      m.rpc "BMC HEALTH SUMMARY TYPE"
      m.field 0, :ien
      m.field 1, :name
    end

    # BMC PATIENT ELIGIBILITY STATUS — GTPTELST^BMCRPC4 (BMCRPC4.m:129):
    # ELIGIBILITY STATUS (#9000001 field 1112, external) ^ preferred name.
    DataMapper.define(:bmc_patient_eligibility_status) do |m|
      m.rpc "BMC PATIENT ELIGIBILITY STATUS"
      m.field 0, :status
      m.field 1, :preferred_name
    end

    # BMC PATIENT FACE SHEET — patient context text/lines.
    DataMapper.define(:bmc_patient_face_sheet) do |m|
      m.rpc "BMC PATIENT FACE SHEET"
      m.text_blob :face_sheet
    end

    # BMC PATIENT HEALTH SUMMARY — patient health-summary text/lines.
    DataMapper.define(:bmc_patient_health_summary) do |m|
      m.rpc "BMC PATIENT HEALTH SUMMARY"
      m.text_blob :health_summary
    end

    # BMC PRINT REFERRAL — PRINT^BMCRPC5(ROOT,BMCREF,BMCPCSE) compiles the
    # STANDARD IHS REFERRAL LETTER into ^TMP("BMCDATA",$J,1) (BMCRPC5.m:50-64):
    # a text array, not a success flag (#210).
    DataMapper.define(:bmc_print_referral) do |m|
      m.rpc "BMC PRINT REFERRAL"
      m.text_blob :letter
    end

    # BMC PROVIDERS — PROV^ORQPTQ2: "IEN^NAME", one row per active PROVIDER
    # key holder (ORQPTQ2.m:100). There is no third piece; the TITLE this
    # mapping once named was never sent (#364).
    DataMapper.define(:bmc_providers) do |m|
      m.rpc "BMC PROVIDERS"
      m.field 0, :duz
      m.field 1, :name
    end

    # BMC REFERRAL STATUS UPDATE — updates the referral status.
    DataMapper.define(:bmc_referral_status_update) do |m|
      m.rpc "BMC REFERRAL STATUS UPDATE"
      m.scalar :result
    end

    # BMC SEARCH REFERRED TO — SRRFRDTO^BMCRPC1(RSLT,SRHSTRNG,REFTYPE): one
    # "~`" record per node, its pieces set by the referral type
    # (BMCRPC1.m:154-221); Referral#search_referred_to names them (#877).
    DataMapper.define(:bmc_search_referred_to) do |m|
      m.rpc "BMC SEARCH REFERRED TO"
      m.text_blob :referred_to
    end

    # BMC UPDATE REFERRAL — updates an existing CHS/RCIS referral.
    DataMapper.define(:bmc_update_referral) do |m|
      m.rpc "BMC UPDATE REFERRAL"
      m.scalar :result
    end

    # ========================================================================
    # REFERRAL DETAIL (BMC*)
    # ========================================================================

    # BMC GET REFERRAL — GTRFBYID^BMCRPC1(RSLT,REFIEN), one RCIS record
    # (#210). The line is CRTMSG^BMCRPC4 with DETAIL=1 (BMCRPC4.m:116-119);
    # its file-90001 values come from LIST^DIC (FIELDS, BMCRPC1.m:62),
    # external unless the field carries I. After piece 47 the line carries
    # the diagnosis section and the MEDHX note sections (RcisWire.sections),
    # which Referral.find names.
    DataMapper.define(:referral_detail) do |m|
      m.rpc "BMC GET REFERRAL"
      m.rcis_record! sections: :sections
      m.field 0, :ien                                # REFIEN (BMCRPC4.m:15)
      m.field 1, :date, :external_date               # REFDATE, .01 (:16)
      m.field 2, :referral_number                    # REFNMBR, .02 (:17)
      m.field 3, :patient_dfn, :integer              # PATIEN, .03 I (:19)
      m.field 4, :patient_name                       # PATNAME (:18,22)
      m.field 5, :hrn                                # PATHRN (:24,52)
      m.field 6, :provider_ien                       # RQSTPRV, .06 internal (:69)
      m.field 7, :facility                           # FCLTYRFT, .0999 (:34, "<UNKNOWN>" :78)
      m.field 8, :appointment_date                   # APPTDT (:36)
      m.field 9, :chs_status                         # CHSSTATS, 1112 (:37)
      m.field 10, :purpose                           # REFPRPS, 1201 (:39)
      m.field 11, :denial_reason                     # DENLRSN, 1114 (:44)
      m.field 12, :chs_eligibility                   # CHSELIG (:25,53)
      m.field 13, :va_eligibility                    # VAELIG (:54)
      m.field 14, :scheduling_notes                  # SCHNOTES, 1301 (:45)
      m.field 15, :type                              # REFTYPE, .04 I: C/I/O/N (:64)
      m.field 16, :visit_type                        # VSTTYPE, .14 I (:65)
      m.field 17, :visit_number                      # VSTNMBR, 1111 (:66)
      m.field 18, :icd_category_ien                  # ICDCATID, .12 I (:67)
      m.field 19, :cpt_category_ien                  # CPTCATID, .13 I (:68)
      m.field 20, :referred_to_ien                   # TYPEEXT: .07/.08/.23 I by type (:70-75)
      m.field 21, :suffix                            # SUFFIX, 101 (:46)
      m.field 22, :schedule_within_days              # SCHWIDAY, 1302 (:79)
      m.field 23, :include_consultation_report       # INCLCSRP, 411 (:90)
      m.field 24, :include_face_sheet                # INCLFSHT, 405 (:84)
      m.field 25, :include_health_summary            # INCLHLSM, 406 (:85)
      m.field 26, :include_history_and_physical      # INCLHSPH, 408 (:87)
      m.field 27, :include_ekg                       # INCLEKG, 407 (:86)
      m.field 28, :include_lab_report                # INCLLBRP, 412 (:91)
      m.field 29, :include_pcc_visit_form            # INCLPCC, 401 (:80)
      m.field 30, :include_prenatal_record           # INCLPRNL, 403 (:82)
      m.field 31, :include_tubal_consent             # INCLTUBL, 404 (:83)
      m.field 32, :include_clinic_notes              # INCLCLNT, 402 (:81)
      m.field 33, :include_xray_report               # INCLXRYR, 409 (:88)
      m.field 34, :include_xray_film                 # INCLXRYF, 410 (:89)
      m.field 35, :priority                          # PRIORITY, "IEN~NAME CODE" (:48-49)
      m.field 36, :problem_ien                       # PROBLEM, 9000010.59 .04 I (:30)
      m.field 37, :other_type_ien                    # OTHERTYPE, .09 I (:71,73)
      m.field 38, :other_type                        # OTHERTYPETEXT (:76-77)
      m.field 39, :snomed_ct                         # SNOMEDCT, 9000010.59 .01 (:29)
      m.field 40, :snomed_term                       # SNOMEDPT, 9000010.59 .019 (:31)
      m.field 41, :consultation_status               # REFCNST, 1306 (:41)
      m.field 42, :consultation_date                 # REFCNDT, 1307 (:42)
      m.field 43, :consulted_by                      # REFCNBY, 1308 (:43)
      m.field 44, :status                            # REFSTATUS, .15 (:92)
      m.field 45, :snomed_code                       # ^BMCREF(REFIEN,22,1,0), 90001.22 .01 (:119)
      m.field 46, :visit_ien                         # VISIT, 9000010.59 .03 I (:32)
      m.field 47, :called_in_by                      # CALLINBY, 104 (:93)
    end

    # ========================================================================
    # ENCOUNTERS / VISITS (BEHOENCX*)
    # ========================================================================

    # BEHOENCX GETVISIT(DATA,IEN) — one visit by VISIT file IEN.
    # GETVISIT^BEHOENCX (BEHOENCX.m:5,8-15): LOOKUP^VSIT(IEN,"I",0) fills
    # VSIT(field) and line 13 emits VSIT("LOC","VDT","SVC","PAT","VID") in
    # that order, then line 14 appends $$ISLOCKED(IEN):
    #   LOC^VDT^SVC^PAT^VID^LOCKED
    # Those are VISIT #9000010 fields .22 HOSPITAL LOCATION, .01 VISIT/ADMIT
    # DATE&TIME, .07 SERVICE CATEGORY, .05 PATIENT NAME, 15001 VISIT ID
    # (FLD^VSITFLD: VSITFLD.m:15-33). Empty when the IEN is not a visit or
    # the visit is DELETED (lines 11-12).
    # Piece 3 is a service category ("A" ambulatory, "I" in-hospital, ...),
    # not an encounter status, and piece 5 is the visit id, not a ward —
    # the :status / :ward labels that sat there were never on this wire
    # (#211). Proven live: test/live/encounter_visit_live_test.rb.
    # BEHOENCX VISITLST(DATA,DFN,BEG,END,LOC,SCEXC,IGPFLG): the patient's
    # visits, newest first, one row each (VISITLST^BEHOENCX, BEHOENCX.m:230-251):
    #   VSTR^LOCNAME^DATE^STATUS^LOCKED^PRV^PRVNM^STANDALONE
    # VSTR is LOC;DATE;SERVICE CATEGORY;VISIT IEN. An appointment pending
    # check-in has no IEN in its VSTR and stops at STATUS (lines 268-269).
    DataMapper.define(:encounter_visit_list) do |m|
      m.rpc "BEHOENCX VISITLST"
      m.context VUECENTRIC
      m.field 0, :visit_string
      m.field 1, :location
      m.field 2, :datetime,      :fileman_datetime
      m.field 3, :category
      m.field 4, :locked,        :boolean
      m.field 5, :provider_ien,  :integer
      m.field 6, :provider
      m.field 7, :standalone,    :boolean
    end

    # BGOVPOV RECENT(RET,INP): a patient's POVs, newest visit first,
    # at most MAX of them (INP is DFN^MAX^VISIT IEN, RECENT^BGOVPOV,
    # BGOVPOV.m:351; a blank MAX is 9999). Row, BGOVPOV.m:348-350 and RECBUILD:
    #   VISIT DATE^FACILITY ID^FACILITY^ICD^ICD TEXT^NARRATIVE^V POV IEN^
    #   VISIT IEN^ICD IEN^LOCKED^ONSET^ASTHMA CONTROL^SNOMED CT
    DataMapper.define(:patient_pov_list) do |m|
      m.rpc "BGOVPOV RECENT"
      m.context VUECENTRIC
      m.field 0,  :visit_date
      m.field 2,  :facility
      m.field 3,  :icd_code
      m.field 4,  :icd_name
      m.field 5,  :narrative
      m.field 6,  :ien
      m.field 7,  :visit_ien
      m.field 10, :onset_date
      m.field 12, :snomed_ct
    end

    # ========================================================================
    # PCC V-FILE READS (BGOVEXAM GET, BGOVHF GET, BGOVPED GET, BGOVPOV GET)
    # ========================================================================
    # The reads VueCentric's BGO components list a patient's or a visit's
    # entries with. Dates come as MM/DD/YYYY (FMTDATE^BGOUTL); the APIs
    # turn them into Dates.

    # BGOVEXAM GET — GET^BGOVEXAM(RET,DFN) (BGOVEXAM.m:14). Exam rows
    # (BGOVEXAM.m:6-9, built at GET+28):
    #   E ^ EXAM NAME ^ VISIT DATE ^ RESULT ^ COMMENT ^ PROVIDER NAME ^
    #   FACILITY NAME ^ PROVIDER IEN ^ LOCATION IEN ^ EXAM IEN ^ V EXAM IEN ^
    #   VISIT IEN ^ VISIT CATEGORY ^ VISIT LOCKED ^ EVENT DATE
    # then refusal rows led by "R" (REFGET^BGOUTL2, BGOVEXAM.m:11-13).
    DataMapper.define(:patient_exams) do |m|
      m.rpc "BGOVEXAM GET"
      m.context VUECENTRIC
      m.field 0,  :kind
      m.field 1,  :exam
      m.field 2,  :visit_date, :slash_date
      m.field 3,  :result
      m.field 4,  :comment
      m.field 5,  :provider_name
      m.field 6,  :facility
      m.field 7,  :provider_ien,     :integer
      m.field 8,  :location_ien,     :integer
      m.field 9,  :exam_ien,         :integer
      m.field 10, :ien,              :integer
      m.field 11, :visit_ien,        :integer
      m.field 12, :service_category
      m.field 13, :visit_locked,     :boolean
      m.field 14, :event_date, :slash_date
    end

    # BGOVHF GET — GET^BGOVHF(RET,INP) (BGOVHF.m:8). INP = DFN ^ LEARN ONLY
    # ^ V HEALTH FACTOR IEN. Row (BGOVHF.m:6-7, built at GET+33):
    #   CATEGORY ^ HEALTH FACTOR ^ VISIT DATE ^ SEVERITY ^ QUANTITY ^
    #   VISIT IEN ^ V HEALTH FACTOR IEN ^ HEALTH FACTOR IEN ^ COMMENT ^
    #   VISIT LOCKED ^ EVENT DATE ^ START DATE ^ END DATE ^ DATED TYPE
    DataMapper.define(:patient_health_factors) do |m|
      m.rpc "BGOVHF GET"
      m.context VUECENTRIC
      m.field 0,  :category
      m.field 1,  :factor
      m.field 2,  :visit_date, :slash_date
      m.field 3,  :severity
      m.field 4,  :quantity
      m.field 5,  :visit_ien,        :integer
      m.field 6,  :ien,              :integer
      m.field 7,  :factor_ien,       :integer
      m.field 8,  :comment
      m.field 9,  :visit_locked,     :boolean
      m.field 10, :event_date, :slash_date
      m.field 11, :start_date, :slash_date
      m.field 12, :end_date, :slash_date
    end

    # BGOVPED GET — GET^BGOVPED(RET,INP) (BGOVPED.m:11). INP = DFN ^ VISIT
    # IEN (optional). Newest first, at most BGO PAT EDU MAX ENTRIES (200).
    # Row (BGOVPED.m:7-10):
    #   TOPIC ^ VISIT DATE ^ LEVEL ^ PROVIDER NAME ^ GROUP/INDIVIDUAL ^
    #   LENGTH ^ CPT ^ COMMENT ^ TOPIC CATEGORY ^ BEHAVIOR ^ OBJECTIVE MET ^
    #   VISIT LOCKED ^ LOCATION NAME ^ V PATIENT ED IEN ^ VISIT IEN ^
    #   TOPIC IEN ^ LOCATION IEN ^ PROVIDER IEN ^ VISIT CATEGORY ^ ICD TEXT ^
    #   COMMENTS ^ ICD IEN ^ CPT IEN ^ READINESS TO LEARN ^ ICD CODE ^
    #   ENTRY DATE
    DataMapper.define(:patient_education) do |m|
      m.rpc "BGOVPED GET"
      m.context VUECENTRIC
      m.field 0,  :topic
      m.field 1,  :visit_date, :slash_date
      m.field 2,  :level
      m.field 3,  :provider_name
      m.field 4,  :group_or_individual
      m.field 5,  :minutes
      m.field 6,  :cpt
      m.field 7,  :comment
      m.field 8,  :topic_category
      m.field 9,  :behavior
      m.field 10, :objective_met
      m.field 11, :visit_locked,     :boolean
      m.field 12, :location
      m.field 13, :ien,              :integer
      m.field 14, :visit_ien,        :integer
      m.field 15, :topic_ien,        :integer
      m.field 16, :location_ien,     :integer
      m.field 17, :provider_ien,     :integer
      m.field 18, :service_category
      m.field 19, :icd_text
      m.field 23, :readiness_to_learn
      m.field 24, :icd_code
      m.field 25, :entered_date, :slash_date
    end

    # BGOVPOV GET — GET^BGOVPOV(RET,INP) (BGOVPOV.m:106). INP = VISIT IEN ^
    # V POV IEN (optional) ^ FORMAT; FORMAT 0 (sent empty) is the detailed
    # row, as GET^BGOVPOV builds it (BGOVPOV.m:191-192 on
    # bcer-9.0-20261119-f67498c-ydb; the header comment at :100-105 lists
    # 29 pieces, the row has 30):
    #   IEN ^ VISIT DATE ^ FACILITY ^ FACILITY NAME ^ ICD ^ EPISODICITY ^
    #   NARRATIVE ^ MODIFIER ^ ONSET ^ STAGE ^ REVISIT ^ CAUSE ^ INJURY DATE ^
    #   EXTERNAL CAUSE ^ PLACE OF INJURY ^ PRIMARY ^ PROVIDER ^ VISIT IEN ^
    #   LOCKED ^ ASTHMA CONTROL ^ SNOMED DESCRIPTION ^ PROVIDER TEXT ^
    #   QUALIFIERS ^ PROBLEM ^ E-CODE ^ ICD NAME ^ ICD IEN ^ NORMAL/ABNORMAL ^
    #   LATERALITY ^ FRACTURE ("<healing text>|<code>")
    # Piece 21 is the concept's description ($$CONC^BSTSAPI piece 4), not
    # its ID: the concept ID (V POV 1101) is not in the row (rpms-rpc#927).
    DataMapper.define(:visit_povs) do |m|
      m.rpc "BGOVPOV GET"
      m.context VUECENTRIC
      m.field 0,  :ien,              :integer
      m.field 1,  :visit_date, :slash_date
      m.field 2,  :facility_code
      m.field 3,  :facility
      m.field 4,  :icd_code
      m.field 5,  :episodicity
      m.field 6,  :narrative
      m.field 7,  :modifier
      m.field 8,  :onset_date, :slash_date
      m.field 9,  :stage
      m.field 10, :revisit
      m.field 11, :cause
      m.field 12, :injury_date, :slash_date
      m.field 13, :external_cause
      m.field 14, :place_of_injury
      m.field 15, :primary_or_secondary
      m.field 16, :provider_name
      m.field 17, :visit_ien,        :integer
      m.field 18, :visit_locked,     :boolean
      m.field 19, :asthma_control
      m.field 20, :snomed_description
      m.field 21, :provider_text
      m.field 22, :qualifiers
      m.field 23, :problem_ien
      m.field 24, :e_code
      m.field 25, :icd_name
      m.field 26, :icd_ien,          :integer
      m.field 27, :normal_abnormal
      m.field 28, :laterality
      m.field 29, :fracture
    end

    # BEHOENCX GETPRV — GETPRV^BEHOENCX(DATA,DFN,VSTR,PRI) (BEHOENCX.m:303):
    # the providers on a visit, from V PROVIDER's AD cross-reference
    # (GETPRV2^BEHOENCX). VSTR's fourth piece names the visit
    # (VSTR2VIS^BEHOENCX); a visit of another patient answers nothing. With
    # PRI set, the primary provider only. Row:
    #   DUZ ^ NAME ^ PRIMARY (1/0) ^ EVENT DATE/TIME (V PROVIDER 1201)
    DataMapper.define(:visit_providers) do |m|
      m.rpc "BEHOENCX GETPRV"
      m.context VUECENTRIC
      m.field 0, :duz,                :integer
      m.field 1, :name
      m.field 2, :primary,            :boolean
      m.field 3, :event_datetime,     :fileman_datetime
    end

    # BEHOART SIGNLIST — SIGNLIST^BEHOART(DATA,DFN,VER) (BEHOART.m:46): the
    # patient's allergy entries (#120.8) the signed-on user may sign (they
    # entered it and it is not signed, $$CANSIGN) or verify (signed and a
    # verify candidate, $$CANVERIF; VER=1 skips GMRA's autoverify check).
    # Row: ADVERSE REACTION IEN ^ ["Verify "]"Adverse Reaction to " REACTANT,
    # or -DFN ^ "No Known Allergies" for an NKA assessment the user entered
    # and has not signed. Read by Allergy.awaiting_signature.
    DataMapper.define(:allergy_sign_list) do |m|
      m.rpc "BEHOART SIGNLIST"
      m.context VUECENTRIC
      m.field 0, :ien
    end

    # BEHOPGAP GETGOAL — GETGOAL^BEHOPGAP(RET,DFN) (BEHOPGAP.m:91): the
    # patient's PATIENT GOALS (#9000093), a global array subscripted by goal
    # number, so each goal arrives as consecutive lines (BEHOPGAP.m:92-97):
    #   IEN ^ GOAL SETTING ^ CREATED ^ CREATED BY ^ LAST MODIFIED ^ FACILITY ^
    #     PROVIDER ^ START DATE ^ FOLLOW-UP DATE ^ STATUS;STATUS NAME ^ GOAL NO
    #   TYPE1 ^ TYPE2 ^ ...          (may be empty)
    #   GOAL NAME
    #   GOAL REASON
    #   REVIEW ^ DATE ^ NOTE         (zero or more)
    # Read line by line by PatientGoal.for_patient.
    DataMapper.define(:patient_goals) do |m|
      m.rpc "BEHOPGAP GETGOAL"
      m.context VUECENTRIC
      m.field 0, :ien, :integer
    end

    # BGOVTM GET — GET^BGOVTM(RET,INP), INP = VISIT IEN ^ PROVIDER IEN: the V
    # ACTIVITY TIME (#9000010.19) entry of that provider on the visit as
    # IEN ^ ACTIVITY TIME ^ TRAVEL MINUTES, 0^0^0 when none, -N^text for a
    # missing visit or provider. Read by Encounter.activity_time.
    DataMapper.define(:visit_activity_time) do |m|
      m.rpc "BGOVTM GET"
      m.context VUECENTRIC
      m.field 0, :ien, :integer
    end

    # BGOVPED2 GETPVED — GETPVED^BGOVPED2(RET,VIEN): the visit's V PATIENT ED
    # (#9000010.16) entries that name a PROBLEM (1103):
    #   PROBLEM IEN ^ TOPIC ^ DATE (MM/DD/YYYY) ^ PROVIDER IEN ^ PROVIDER ^
    #   V PATIENT ED IEN ^ CODE ^ SUBTOPIC ^ LEVEL ^ MINUTES ^ READINESS ^ MNEMONIC
    # Read by PatientEducation.problem_linked.
    DataMapper.define(:problem_linked_education) do |m|
      m.rpc "BGOVPED2 GETPVED"
      m.context VUECENTRIC
      m.field 0, :problem_ien, :integer
    end

    # ========================================================================
    # PCC DATA ENTRY PICKERS (BGOVEXAM GETTYPES, BGOVEXAM GETRSLTS, BGOVHF
    # GETTYPES, BGOVPED GETNAME, BGOVPED2 TOPIC)
    # ========================================================================
    # The lists VueCentric's BGO components offer when a visit's exams,
    # health factors and education are entered. Read by ExamComponent,
    # HealthFactor and PatientEducation; each API checks the rows itself.

    # BGOVEXAM GETTYPES — GETTYPES^BGOVEXAM: each EXAM (#9999999.15) entry
    # that is not INACTIVE (.04) and is not nutritional screening (CODE 40),
    # in IEN order, as IEN ^ NAME (.01) ^ CODE (.02) ^ CPT (.11, internal).
    DataMapper.define(:exam_entry_types) do |m|
      m.rpc "BGOVEXAM GETTYPES"
      m.context VUECENTRIC
      m.field 0, :ien, :integer
    end

    # BGOVEXAM GETRSLTS — GETRSLTS^BGOVEXAM(RET,EXAM) -> VXAMR^AUPNCIX: the
    # V EXAM RESULT (#9000010.13, .04) values allowed for an exam, by
    # external name, one per row; none for an exam not on file.
    DataMapper.define(:exam_results) do |m|
      m.rpc "BGOVEXAM GETRSLTS"
      m.context VUECENTRIC
      m.scalar :result
    end

    # BGOVHF GETTYPES — GETTYPES^BGOVHF(RET,INP), INP 2 for the learning
    # categories only: each HEALTH FACTORS (#9999999.64) entry not inactive
    # (.13 at an IHS site), as NAME ^ CATEGORY NAME ^ SEX ^ ENTRY TYPE ^ IEN ^
    # QUANTITY PHRASE (.11) ^ LEVEL PHRASE (.12) ^ DATED (1 when the factor
    # is on BGO HF START/END DATES). Patch 31 added the eighth piece
    # (BGOVHF.m:144 on bcer-9.0-20261130-3607119).
    DataMapper.define(:health_factor_entry_types) do |m|
      m.rpc "BGOVHF GETTYPES"
      m.context VUECENTRIC
      m.field 0, :name
    end

    # BGOVPED GETNAME — GETNAME^BGOVPED(RET,EDT): the category an EDUCATION
    # TOPICS (#9999999.09) entry is filed under: its major topic's name,
    # else its ICD diagnosis, CPT or SNOMED CT term; empty when none.
    DataMapper.define(:education_topic_category) do |m|
      m.rpc "BGOVPED GETNAME"
      m.context VUECENTRIC
      m.scalar :category
    end

    # BGOVPED2 TOPIC — TOPIC^BGOVPED2: the BGO PROBLEM EDUCATION parameter's
    # list (entity ALL), as SEQUENCE ^ NAME ^ MNEMONIC (.02) of each
    # #9001002.5 entry it names.
    DataMapper.define(:problem_education_subtopics) do |m|
      m.rpc "BGOVPED2 TOPIC"
      m.context VUECENTRIC
      m.field 0, :sequence, :integer
    end

    # ORWDXIHS CLININD — CLININD^ORWDXIHS(DATA,DFN,VIEN,OI,SNOMED) -> SNOMED:
    # the patient's problems with a SNOMED CT concept as clinical indications,
    # by subscript (1 the visit's POV, 2-6 the problem statuses):
    #   NARRATIVE ^ POV|PL ^ ICD ^ PROBLEM IEN ^ CONCEPT ID
    # Read by Order.clinical_indications.
    DataMapper.define(:order_clinical_indications) do |m|
      m.rpc "ORWDXIHS CLININD"
      m.context VUECENTRIC
      m.field 0, :name
    end

    # BEHOCACV LIST — LIST^BEHOCACV(DATA,DFN): the patient's postings
    # (ENCOVER^TIUPP3) then active record flags (GET^BEHOCACV):
    #   TIU IEN ^ A|C|W|D ^ TITLE ^ MODIFIER ^ DATE ^ ADDENDUM
    #   ASSIGNMENT IEN ^ F ^ FLAG ^ FLAG TYPE ^ ASSIGNED ^ FLAG NUMBER
    # The allergies row has no IEN. Read by Patient.postings.
    DataMapper.define(:patient_postings) do |m|
      m.rpc "BEHOCACV LIST"
      m.context VUECENTRIC
      m.field 1, :letter
    end

    DataMapper.define(:encounter_visit) do |m|
      m.rpc "BEHOENCX GETVISIT"
      m.context VUECENTRIC
      m.field 0, :location_ien,     :integer
      m.field 1, :datetime_raw
      m.field 2, :service_category
      m.field 3, :patient_dfn,      :integer
      m.field 4, :visit_id
      m.field 5, :locked,           :boolean
    end

    # BEHOENCX FETCH(DATA,DFN,VSTR,PRV,CREATE) — resolve (and optionally
    # create) a visit from a visit string, returning its context. The ONE
    # mapping for this RPC (#213): Encounter.open sends CREATE=0 (a read),
    # Encounter.create sends CREATE=1/-1 (the visit-create path).
    # Params positionally (FETCH^BEHOENCX: BEHOENCX.m:32; registry formals
    # DATA,DFN,VSTR,PRV,CREATE): DFN; VSTR "LOC;FM_DATETIME;SVC_CAT[;VISITIEN]"
    # — with the 4th piece VSTR2VIS uses that IEN and never searches
    # (BEHOENCX.m:107-111), without it FNDVIS searches a 60-minute window
    # (lines 64-94); PRV (provider IEN, optional — line 36 defaults it to DUZ
    # when the user is a provider); CREATE (-1 always create, 0 never — FNDVIS
    # sets IN("NEVER ADD"), line 80 — 1 create if not found). Creation descends
    # to GETVISIT^BSDAPI4 / GETVISIT^BEHOENC1 (lines 82-84), the IHS PCC
    # visit API; GETVISIT^BEHOENCX itself never creates.
    # Reply (header lines 30-31; built at lines 41-46):
    #   LOCNAME^LOCABBR^ROOMBED^PROVIEN^PROVNAME^VISITIEN^VISITID^LOCKED^ERRORTXT
    # 1-2 = ^SC(LOC,0) pieces 1-2; 3 = ^DPT(DFN,.101) room-bed; 4 = PRV;
    # 5 = ^VA(200,PRV,0) piece 1; 6-8 only when the visit resolved (IEN>0);
    # 9 only when it did not ("-1^text" from FNDVIS or VIS2VSTR, lines 85
    # and 117-118). There is no location IEN and no ward on this wire.
    # Proven live (CREATE=0 and 1): test/live/encounter_visit_live_test.rb.
    DataMapper.define(:encounter_fetch) do |m|
      m.rpc "BEHOENCX FETCH"
      m.context VUECENTRIC
      m.field 0, :location_name
      m.field 1, :location_abbrev
      m.field 2, :room_bed
      m.field 3, :provider_ien,  :integer
      m.field 4, :provider_name
      m.field 5, :visit_ien,     :integer
      m.field 6, :visit_id
      m.field 7, :locked,        :boolean
      m.field 8, :error
    end

    # BEHOENCX CHKVISIT(DATA,IEN) (CHKVISIT^BEHOENCX, BEHOENCX.m:329-337).
    # The reply is empty when BEHOXQPC is absent (BEHOENCX.m:330); otherwise
    # it is one POV row and one E&M row. CV1 overwrites piece 1 (the status
    # code) with the component name, so the text is the only signal.
    # Satisfied texts are per component. POV: "Visit has POV" (NOPOV,
    # BEHOXQPC.m:10, code -2). E&M: "Visit has E&M code" (NEEDSEMC,
    # BEHOXQPC.m:59, code -2), "E&M code not required." (NEEDSEMC,
    # BEHOXQPC.m:55, code -7), "Provider does not require E&M code"
    # (NEEDSEMC, BEHOXQPC.m:61, code -5). A satisfied text counts only for
    # its own component. Missing:
    # "Notification was delivered", "Notification exists", "Notification is
    # disabled". Not checked: "Visit has no note", "No primary provider",
    # "Bad visit specifier". Any other text, and a nil message, stays: the
    # server has not said the component is present. CHKVISIT is not
    # side-effect free: when a visit has a note and lacks a POV or E&M
    # code, SEND^BEHOXQPC files an alert to the primary provider
    # (BEHOXQPC.m:64-74).
    # Proven live: test/live/encounter_visit_live_test.rb.
    DataMapper.define(:encounter_chkvisit) do |m|
      m.rpc "BEHOENCX CHKVISIT"
      m.context VUECENTRIC
      m.field 0, :component
      m.field 1, :message
    end

    # ========================================================================
    # IHS STANDARD TERMINOLOGY (BSTS*), option BSTSRPC (rpms-rpc#916)
    # ========================================================================

    # BSTS SNOMED SEARCH — SEARCH^BSTSRPC(DATA,SEARCH,PC): a BMX typed
    # header (HDR^BSTSRPC, BSTSRPC.m:312-318), then one row per concept
    # (:128-129): PRB_DSC ^ PRB_TRM ^ PREF_DSC ^ PREF_TRM ^ CONCID ^ DTSID ^
    # FSN_DSC ^ FSN_TRM ^ ISA ^ ICD ^ SUBSETS ^ 10D ^ SYNONYMS ^ ISA_SYN_HDR ^
    # MAPPED_ICD ^ PROMPT_LATERALITY ^ DEFAULT_STATUS ^ REQUIRE_EPISODICITY.
    # ICD, SUBSETS and SYNONYMS are $C(28)-joined lists; only ICD is mapped.
    DataMapper.define(:bsts_search) do |m|
      m.rpc "BSTS SNOMED SEARCH"
      m.context "BSTSRPC"
      m.field 0, :description_id
      m.field 1, :term
      m.field 3, :preferred_term
      m.field 4, :concept_id
      m.field 5, :dts_id
      m.field 7, :fsn
      m.field 9, :icd
    end

    # BSTS GET CONCEPT DETAIL — DETAIL^BSTSRPC1(DATA,DTSID): a BMX typed
    # header (HDR^BSTSRPC1, BSTSRPC1.m:252-257), then one row (:97-126):
    # PRB_DSC ^ PRB_TRM ^ PREF_DSC ^ PREF_TRM ^ CONCID ^ DTSID ^ FSN_DSC ^
    # FSN_TRM ^ ICD ($C(28)-joined) ^ PROMPT_LATERALITY ^ DEFAULT_STATUS ^
    # REQUIRE_EPISODICITY ^ PROMPT_AF ^ SELECTABLE ("Y" or empty). An IEN no
    # concept has answers the header alone.
    DataMapper.define(:bsts_concept_detail) do |m|
      m.rpc "BSTS GET CONCEPT DETAIL"
      m.context "BSTSRPC"
      m.field 1, :term
      m.field 3, :preferred_term
      m.field 4, :concept_id
      m.field 5, :dts_id
      m.field 7, :fsn
      m.field 8, :icd
      m.field 9, :prompt_laterality, :boolean
      m.field 10, :default_status
      m.field 11, :requires_episodicity, :boolean
      m.field 12, :prompt_abnormal_finding, :boolean
      m.field 13, :selectable
    end

    # BSTS GET CODESETS — CDSET^BSTSRPC(DATA,INPUT) (BSTSRPC.m:372-437): a
    # BMX typed header (T00010CODE^T04096CODESET_NAME), then CODE ^ NAME per
    # code set. INPUT "1" asks for the local listing.
    DataMapper.define(:bsts_code_sets) do |m|
      m.rpc "BSTS GET CODESETS"
      m.context "BSTSRPC"
      m.field 0, :id
      m.field 1, :name
    end

    # BSTS SEARCH TYPE AHEAD — TAHEAD^BSTSRPC1(DATA,NMID,COUNT,SEARCH,SUBSETS)
    # (BSTSRPC1.m:129-250): the words the local cache's terms hold that start
    # with SEARCH, for a picker as the user types. A BMX typed header
    # (T04096RESULTS), then one word per row. An empty SEARCH answers no rows
    # and sets BMXSEC (:153), so the API refuses it before the wire.
    DataMapper.define(:bsts_type_ahead) do |m|
      m.rpc "BSTS SEARCH TYPE AHEAD"
      m.context "BSTSRPC"
      m.field 0, :word
    end

    # BSTS GET SUBSET LIST — SUBSET^BSTSRPC(DATA,INPUT) (BSTSRPC.m:320-370 on
    # the bcer-9.0 image): NMID | LOCAL | DEBUG | IPL. The routine forces
    # LOCAL to 1 (:339), so it reads the local cache's subsets (the "E" index
    # of file #9002318.4, SUBSET^BSTSAPIA). A BMX typed header
    # (T04096SUBSET^T04096DISPLAY_SUBSETS), then SUBSET ^ DISPLAY per subset;
    # DISPLAY drops a leading "SRCH ". IPL 1 keeps only the SRCH subsets, the
    # problem list's.
    DataMapper.define(:bsts_subsets) do |m|
      m.rpc "BSTS GET SUBSET LIST"
      m.context "BSTSRPC"
      m.field 0, :name
      m.field 1, :display_name
    end

    # BSTS ICD9 TO SNOMED — ICD2SMD^BSTSRPC(DATA,INPUT) (BSTSRPC.m:136-304):
    # ICD9 | SUBSETS ("~"-joined). It asks ICD2SMD^BSTSAPID with LOCAL blank,
    # which reads as local (BSTSAPID.m:182), so the local cache answers first
    # (ICD2SMD^BSTSAPIF); a code it maps to nothing is then asked of the DTS
    # seam, which answers nothing on a stack with no terminology server
    # (cloud-rpms ADR-0018). A BMX typed header
    # (T00050CONCID^T00050DESC_ID^T00250PREF_TRM^T04096RELATIONS^T04096SUBSETS^T04096ICD9),
    # then CONCID ^ DESC_ID ^ PREF_TRM ^ RELATIONS ^ SUBSETS ^ ICD9 per
    # concept (:300). RELATIONS ($C(28)-joined, each $C(29)-joined) and
    # SUBSETS ($C(28)-joined) hold spaces, and the CIA line delivers those
    # separators as spaces, so they are not mapped. A text input ("?" first)
    # searches instead; Terminology.from_icd9 refuses it.
    DataMapper.define(:bsts_icd9_to_snomed) do |m|
      m.rpc "BSTS ICD9 TO SNOMED"
      m.context "BSTSRPC"
      m.field 0, :concept_id
      m.field 1, :description_id
      m.field 2, :preferred_term
      m.field 5, :icd
    end

    # BSTS GET USER PREFS — GET^BSTSUPRF(DATA,NMID) (BSTSUPRF.m:90-136): the
    # signed-on user's (DUZ) search preferences for a code set, from file
    # #9002318.7. A BMX typed header (T00100SETTINGS), then one row,
    # FS | CNT | PC | AC: search type (F fully specified name, S synonym),
    # records to return (25, 50, 100, 200 or ALL), show parents and children
    # (1/0), disable autocomplete (1/0). "|||" when the user has saved none.
    DataMapper.define(:bsts_user_prefs) do |m|
      m.rpc "BSTS GET USER PREFS"
      m.context "BSTSRPC"
      m.field 0, :settings
    end

    # BSTS SET USER PREFS — SET^BSTSUPRF(DATA,NMID,INPUT) (BSTSUPRF.m:6-88):
    # files FS | CNT | PC | AC for the signed-on user in file #9002318.7. The
    # routine NEWs NMID before reading it (:24), so every save files under
    # SNOMED CT (36) whatever NMID is sent. All four blank resets: the user's
    # SNOMED CT entry is deleted (RESET, :138-171). A BMX typed header
    # (T00001RESULT^T00100ERROR_MESSAGE), then "1^" filed or "-1^<text>"
    # refused ("Invalid Record Count Value", "Could not file entry", ...).
    DataMapper.define(:bsts_set_user_prefs) do |m|
      m.rpc "BSTS SET USER PREFS"
      m.context "BSTSRPC"
      m.field 0, :result
      m.field 1, :message
    end

    # BSTS LOG SELECTED CONCEPT — SELECT^BSTSRPC1(DATA,CONCID,NMID,DESCID,SUBSET)
    # (BSTSRPC1.m:9-57): VueCentric's call after a concept is picked, which
    # queues the pick for DTS (LOG^BSTSAPIL, ^XTMP("BSTSPROCQ","L")) when
    # concept-selection logging is on. A BMX typed header (T00001SUCCESS),
    # then "1". BSTS*2.0*7 switched that logging off in CENABLE^BSTSAPIL
    # (it quits 0), so on these builds the call answers "1" and queues
    # nothing. A blank CONCID answers nothing and sets BMXSEC (:29).
    DataMapper.define(:bsts_log_selected) do |m|
      m.rpc "BSTS LOG SELECTED CONCEPT"
      m.context "BSTSRPC"
      m.field 0, :success
    end
    # ========================================================================
    # PHR / CCD (BEHOCCD*, BEHOCIR*)
    # ========================================================================

    # BEHOCIR1 GETCCDS — CCD documents for patient (Phr.for_patient)
    # Format per line: IEN^DATE^SOURCE^TITLE^TYPE, UNPROVEN. The rows are
    # GETIMGS^MAGSIXG1's (VistA Imaging, not in the FOIA release), and no build
    # has answered one: GETCCDS keeps rows 0 and 1 as given and data rows
    # whose piece 10 is CCD-SUMMARY (BEHOCIR1.m:14-19), so piece 5 is not
    # the type (#698).
    DataMapper.define(:ccd_document) do |m|
      m.rpc "BEHOCIR1 GETCCDS"
      m.context VUECENTRIC
      m.field 0, :ien, :integer
      m.field 1, :date, :fileman_date
      m.field 2, :source
      m.field 3, :title
      m.field 4, :type
    end

    # BEHOCCD GETREF — GETREF^BEHOCCD(RSLT,VISITS) takes the visit IENs as a
    # list parameter (VISITS(1), VISITS(2), ...) and hands them to
    # GETREFFV^BMCAPIS (BEHOCCD.m:82-92), which answers one row per V REFERRAL
    # (#9000010.59) entry on each visit (BMCAPIS.m:45):
    #   VISIT ^ RCIS_REFERRAL_IEN ^ PATIENT_IEN ^ PURPOSE ^ STATUS ^
    #   REFERRAL_NUMBER ^ VENDOR_FAX ^ VENDOR_DIRECT_PARTICIPANT ^
    #   VENDOR_DIRECT_EMAIL ^ VENDOR_NAME
    # PURPOSE, STATUS, the number and the vendor's fields are external values
    # of the RCIS REFERRAL (#90001) entry and its vendor; they are empty when
    # the V REFERRAL names no RCIS referral (#221).
    DataMapper.define(:ccd_referral) do |m|
      m.rpc "BEHOCCD GETREF"
      m.context VUECENTRIC
      m.field 0, :visit_ien, :integer
      m.field 1, :referral_ien, :integer
      m.field 2, :patient_ien, :integer
      m.field 3, :purpose
      m.field 4, :status
      m.field 5, :referral_number
      m.field 6, :vendor_fax
      m.field 7, :vendor_direct_participant
      m.field 8, :vendor_direct_email
      m.field 9, :vendor_name
    end

    # BGOVIMM GET — the patient's immunization history (multi-line). INP is
    # DFN ^ what, "I" asking for the V IMMUNIZATION rows only (F forecast,
    # C contraindications and R refusals are the other letters; GET^BGOVIMM5:
    # BGOVIMM5.m:206-212). On an IHS site (DUZ("AG")="I") each dose is one
    # "I" row built from the Immunization package's IMMHX^BIRPC data elements
    # and then overlaid (BGOVIMM5.m:231-275); the positions match the
    # non-IHS branch's documented row (:288-308):
    #   "I" ^ SHORT_NAME ^ DATE (MM/DD/YYYY) ^ V_IMM_IEN ^ OTHER_LOC ^
    #   GROUP ^ VACCINE_IEN ^ LOT ^ REACTION ^ VIS_DATE ^ AGE ^ VISIT_DATE ^
    #   PROVIDER (IEN~NAME) ^ SITE (CODE~NAME) ^ VOLUME ^ VISIT_IEN ^
    #   VISIT_CATEGORY ^ VACCINE_NAME ^ LOCATION (IEN~NAME) ^ VISIT_LOCKED ^
    #   EVENT_DATE (FileMan, IHS only) ^ ... ^ VFC_ELIGIBILITY (label, :24) ^
    #   ... ^ MANUFACTURER (:26) ^ "RPMS"
    # Immunization.for_patient keeps the "I" rows and splits the ~ pairs.
    DataMapper.define(:immunization_list) do |m|
      m.rpc "BGOVIMM GET"
      m.context VUECENTRIC
      m.field 0,  :record_type
      m.field 3,  :ien
      m.field 7,  :lot_number
      m.field 12, :performer
      m.field 13, :site
      m.field 14, :dose_quantity, :float
      m.field 17, :vaccine_display
      m.field 20, :occurrence_datetime, :fileman_datetime
      m.field 25, :manufacturer
    end

    # BGOVIMM GET with "F" — the patient's immunization forecast, the due list
    # VueCentric's immunization component shows. GET^BGOVIMM5 calls
    # IMMFORC^BIRPC (BGOVIMM5.m:216; BIRPC.m:119-200) and files each "^" piece
    # of its answer as an "F" row, turning "|" into "^" (ADD, :321):
    #   F ^ VACCINE ^ STATUS   one due vaccine: "  <name>|due" or "|past due",
    #                          "*RB*" after it when risk based (BIRPC.m:188-196)
    #   F ^ No immunizations due.   none due (BIRPC.m:176-178)
    #   F ^ <text>. #<code>    the package produced no forecast: its error text
    #                          from BI TABLE ERROR CODE (ERRCD^BIUTL2), e.g.
    #                          #314 forecasting disabled in the site parameters
    #                          (BIPATUP.m:49)
    # Immunization.forecast tells the three apart.

    DataMapper.define(:immunization_forecast) do |m|
      m.rpc "BGOVIMM GET"
      m.context VUECENTRIC
      m.field 0, :record_type
      m.field 1, :item
      m.field 2, :status
    end

    # BGOVIMM PROFILE — the patient's Immunization Profile, the text
    # VueCentric's immunization component shows. PROFILE^BGOVIMM2
    # (BGOVIMM2.m:129-132) is IMMPROF^BIRPC(.RET,DFN,"","") (BIRPC.m:219-276):
    # one line per ^BIP(DFN,1,N,0) line, each ending $C(30), then a last line
    # of $C(31)$C(31) and any error text. A patient not in the Immunization
    # Register gets three lines saying so (BIRPC.m:246-254); an error in the
    # first line (no DFN, deceased, no profile produced) comes back as
    # -1082^text (IMMERR^BGOVIMM). Immunization.text_summary reads it.
    DataMapper.define(:immunization_profile) do |m|
      m.rpc "BGOVIMM PROFILE"
      m.context VUECENTRIC
      m.text_blob :content
    end

    # BGOVIMM SET — SET^BGOVIMM, the write VueCentric's immunization
    # component files a dose with. One INP param (BGOVIMM.m, "Add/Edit
    # immunization"):
    #   Visit IEN [1] ^ Historical [2] ^ Patient IEN [3] ^ Imm IEN [4] ^
    #   V File IEN [5] ^ Provider IEN [6] ^ Location [7] ^ Other Location [8] ^
    #   Imm Date [9] ^ Lot IEN [10] ^ Reaction [11] ^ VIS Date [12] ^
    #   Dose Override [13] ^ Inj Site [14] ^ Volume [15] ^ ...
    # It files through ADDEDIT^BIRPC3 and answers the V IMMUNIZATION IEN, or
    # -n^text (the package's own refusals as -1082^text #code, IMMERR).
    # Immunization.record sends it.
    DataMapper.define(:immunization_set) do |m|
      m.rpc "BGOVIMM SET"
      m.context VUECENTRIC
      m.scalar :result
    end

    # BEHOCIR GETNUM — CCD count and reconciliation status
    # Format: TOTAL^RECONCILED
    DataMapper.define(:immunization_count) do |m|
      m.rpc "BEHOCIR GETNUM"
      m.context VUECENTRIC
      m.field 0, :total, :integer
      m.field 1, :reconciled, :integer
    end

    # BEHOCCD PHR — PHR^BEHOCCD(RET,DFN) (BEHOCCD.m:4-10) answers one line:
    # "0" when the patient has no PHR ACCESS DATE (#9000001.8801) entry,
    # otherwise ACCESS ^ DATE for the latest entry. ACCESS is its field .02,
    # 1 YES or 0 NO, read from the "ACT" index ^AUPNPAT(DFN,88,"ACT",DATE,
    # ACCESS); DATE is the entry's date (its IEN, DINUM) as MM/DD/YYYY
    # (FMTDATE^BGOUTL). There is no message line (#221).
    DataMapper.define(:phr_access) do |m|
      m.rpc "BEHOCCD PHR"
      m.context VUECENTRIC
      m.field 0, :has_access, :boolean
      m.field 1, :answered_on
    end

    # ========================================================================
    # SESSION BOOTSTRAP (CIAVCXUS*)
    # ========================================================================
    #
    # CIAVMRPC GETPAR is deliberately NOT mapped (#239). It fetched the
    # VueCentric client's own config root ("CIAVM DEFAULT SOURCE"), the path
    # the Windows shell loads its component registry from: tier V, legacy
    # under ADR 0004 (reads client session/widget state). A frontend-agnostic
    # consumer has no CIAVM config root. Its other use, reading site
    # parameters such as BGO CC PREFIX TEXT, is site configuration that
    # belongs in the captured L2/L3 overlay, not in an RPC round-trip.
    #
    # CIAVMCFG GETREG is deliberately NOT mapped (#522). It dumps VueCentric's
    # widget registry (^CIAVOBJ) as ID=VALUE lines. A web app has no use for
    # that client state, so Session.bootstrap neither calls it nor returns
    # :registry.

    # CIAVCXUS VIMINFO — VIMINFO^CIAVCXUS. One row, documented by the routine
    # (CIAVCXUS.m:20-21) and built at CIAVCXUS.m:25-31:
    #   DUZ ^ NAME ^ PTMOUT;STMOUT;CNTDN ^ COMPOSE MODE ^ DESIGN MODE
    # Piece 3 holds the CIAVM PRIMARY/SECONDARY TIMEOUT and COUNTDOWN INTERVAL
    # parameters joined by ";"; pieces 4-5 are $$HASKEY of CIAV COMPOSE and
    # CIAV DESIGN (1/0). It carries no site: an unknown user answers "" (#221).
    DataMapper.define(:session_vim_info) do |m|
      m.rpc "CIAVCXUS VIMINFO"
      m.context VUECENTRIC
      m.field 0, :duz, :integer
      m.field 1, :user_name
      m.field 2, :timeouts
      m.field 3, :compose_mode, :boolean
      m.field 4, :design_mode, :boolean
    end

    # ORWU HAS OPTION ACCESS — whether the signed-on user may run one option,
    # by Kernel's own rule. HASOPTN(VAL,OPTION), ORWU.m: VAL=+$$ACCESS^XQCHK(
    # DUZ,OPTION), then 1 when that is positive, else 0. An option that does
    # not exist also answers 0. Consumer: Authentication.option_access.
    DataMapper.define(:user_option_access) do |m|
      m.rpc "ORWU HAS OPTION ACCESS"
      m.scalar :access
    end

    # ========================================================================
    # SITE / DIVISION CONTEXT (BEHOSICX*)
    # ========================================================================

    # BEHOSICX SITEINFO — the authenticated user's current site. The RPC
    # takes no params and returns a single site across 11 response lines
    # (not multi-record, not caret-delimited). Live shape:
    #   [0]  "RPMS.MEDSPHERE.COM"   → domain
    #   [1]  "DEMO IHS CLINIC"      → name
    #   [2]  "8904"                 → abbreviation
    #   [3]  "ILLINOIS"             → state
    #   [4]  ""                     → (reserved)
    #   [5]  "123 ELM STREET"       → address
    #   [6]  ""                     → (reserved)
    #   [7]  "ANYWHERE"             → city
    #   [8]  "99999"                → zip
    #   [9]  "7819"                 → ien
    #   [10] (unknown, ignored)
    DataMapper.define(:site_info) do |m|
      m.rpc "BEHOSICX SITEINFO"
      m.context VUECENTRIC
      m.line_field 0, :domain
      m.line_field 1, :name
      m.line_field 2, :abbreviation
      m.line_field 3, :state
      m.line_field 5, :address
      m.line_field 7, :city
      m.line_field 8, :zip
      m.line_field 9, :ien, :integer
    end

    # ========================================================================
    # PROBLEM LIST WRITE PATHS (BGOPROB*)
    # ========================================================================

    # BGOPROB SET — SET^BGOPROB (BGOPROB.m:225), the IPL problem writer.
    # Broker formals after RET: DFN, PRIEN (empty = new), VIEN, ARRAY (list
    # param of "P"/"A"/"Q" lines — BGOPROB.m:218-222,232-236), SPEC, PIP.
    # Returns the problem IEN on success (BGOPROB.m:322) or -CODE^text via
    # ERR^BGOUTL (BGOUTL.m:408-409): -1001 unknown patient (:268), -1048
    # unresolvable ICD (:273), -1049 missing location (:276).
    # (The former binding here, BGOPROB1 EDPROB, is a READ — "Get active
    # problems for a patient" — and silently ignored write payloads: #217.)
    DataMapper.define(:problem_set) do |m|
      m.rpc "BGOPROB SET"
      m.context VUECENTRIC
      m.scalar :result
    end

    # BGOPROB DEL — DEL^BGOPROB (BGOPROB.m:210) → DEL^BGOPROB3. One param:
    # Problem IEN ^ TYPE ^ DELETE REASON ^ COMMENT ^ PROB ID (BGOPROB.m:209;
    # REASON/COMMENT are pieces 3/4 in DEL^BGOPROB3). Logical delete: sets
    # status "D" plus deletion audit fields. Returns "" on success.
    DataMapper.define(:problem_remove) do |m|
      m.rpc "BGOPROB DEL"
      m.context VUECENTRIC
      m.scalar :result
    end

    # BGOPROB2 DUPCHK — DUPCHK^BGOPROB2(RET,INP) (BGOPROB2.m:92), the check
    # VueCentric's problem entry runs before it adds a concept. One param:
    #   DFN ^ SNOMED CT ^ laterality attribute|qualifier ^ problem IEN
    # (the routine's own header names the pieces one place off; it reads
    # them at :94-99). One row per problem on file, not deleted, for the
    # concept or an equivalent lateralized one (EQUIV^BSTSAPI; the APCT and
    # ASLT cross-references), or one row with IEN 0, the concept as a new
    # entry (:117-129, SETDATA :226):
    #   IEN ^ SNOMED CT ^ laterality ^ description ID ^ narrative ^ exact ^
    #   laterality text ^ ICD codes (;-joined) ^ status ^ default status ^
    #   prompts laterality (Y) ^ lateralized (1/0)
    # Read line by line by Problem.duplicate_check.
    DataMapper.define(:problem_duplicate_check) do |m|
      m.rpc "BGOPROB2 DUPCHK"
      m.context VUECENTRIC
      m.field 0, :ien
    end

    # ========================================================================
    # INTEGRATED PROBLEM LIST READS (BGOPROB GET, BGOPROB1 GETONE / EDPROB)
    # ========================================================================

    # BGOPROB GET — GET^BGOPROB(RET,DFN,TYP,CPTYP,NUM,ACT) (BGOPROB.m:61).
    # Rows led by a type letter: one "P" row per problem (26 pieces after
    # the letter, documented at BGOPROB.m:40-42), then that problem's "P1",
    # "F", "Q", "A", "N" and care plan rows. Read line by line by
    # Problem.integrated.
    DataMapper.define(:problem_integrated) do |m|
      m.rpc "BGOPROB GET"
      m.context VUECENTRIC
      m.field 0, :type
    end

    # BGOPROB1 GETONE — GETONE^BGOPROB1(RET,PRIEN,PIP) (BGOPROB1.m:315): the
    # rows GET2^BGOPROB writes for one problem, any status, with its care
    # plan entries. Nothing for a problem IEN not on file.
    DataMapper.define(:problem_integrated_one) do |m|
      m.rpc "BGOPROB1 GETONE"
      m.context VUECENTRIC
      m.field 0, :type
    end

    # BGOPROB1 EDPROB — EDPROB^BGOPROB1(RET,DFN,EXT) (BGOPROB1.m:257): the
    # patient's active problems that carry a SNOMED CT concept, from the
    # ACTIVE cross-reference. With EXT=1 a row is
    #   IEN ^ NARRATIVE ^ SNOMED CT ^ ICD ^ STATUS ^ EYE DX ^ DATE OF DX ^
    #   DATE RECORDED ^ DATE RESOLVED ^ SOURCE OF DATE OF DX
    DataMapper.define(:problem_coded_active) do |m|
      m.rpc "BGOPROB1 EDPROB"
      m.context VUECENTRIC
      m.field 0, :ien, :integer
      m.field 1, :narrative
      m.field 2, :snomed_ct
      m.field 3, :icd_code
      m.field 4, :status
      m.field 5, :eye_dx
      m.field 6, :diagnosed_on
      m.field 7, :recorded_on
      m.field 8, :resolved_on
      m.field 9, :diagnosis_date_source
    end

    # BGOUTL CHKSEC — CHKSEC^BGOUTL(RET,INP) (BGOUTL.m:32), how the BGO
    # components decide what the signed-on user may do. One param:
    #   KEY1|KEY2|... ^ PARAM1|PARAM2|... ^ USER IEN (optional)
    # Answers 1/0 per key (HASKEY^BEHOUSCX) and, per parameter, the user's
    # own setting and the first user class of theirs that sets it true:
    #   K1|K2 ^ USERSETTING~CLASSNAME|...
    # A USER IEN other than DUZ is refused -1053^text.
    DataMapper.define(:component_security) do |m|
      m.rpc "BGOUTL CHKSEC"
      m.context VUECENTRIC
      m.scalar :result
    end

    # BGOPROB GET CLASS: the #8994 registry sends this name to
    # DICLASS^BGOASLK (.broker_dumps_8994_20260607.txt:3103
    # "BGOPROB GET CLASS^DICLASS^BGOASLK^2"), which is "Get the
    # classifications for an asthma DX" (BGOASLK.m:52-67): ONE param
    # "ICD ^ SNOMED ^ class type" (BGOASLK.m:53), "" unless $$CHECK^BGOASLK
    # says the dx is asthma (BGOASLK.m:58-60), and TWO-piece rows out of
    # ^APCDPLCL (BGOASLK.m:65). It is not a problem list and takes no DFN.
    # The former :problem_filter mapping declared a ten-piece ORQQPL row
    # over it and Problem.filter called it with (DFN, scope_code) — an
    # invented capability of the same class as the retired BHDPTRPC family
    # (#174/#184). It is rebound deliberately, as the asthma-classification
    # read it is: :problem_asthma_classes, Problem.asthma_classes (#957).

    # ========================================================================
    # VISIT DATA ENTRY WRITES (BGOVPOV*, BGOVHF*, BGOVEXAM*, BGOVMSR*, BGOVCPT*)
    # ========================================================================
    # Each visit-data type has its own SET RPC. (BGOVUPD SET, the former
    # shared binding, writes V UPDATE/REVIEWED #9000010.54 only — #217.)
    # All four return the saved V-file IEN on success or -CODE^text via
    # ERR^BGOUTL; visit validation errors come from CHKVISIT^BGOUTL
    # (-1002 no visit / -1003 unknown visit — BGOUTL.m:283-284).

    # BGOVPOV SET — SET^BGOVPOV (BGOVPOV.m:291). Formals after RET:
    # INP, QUAL, INJ, NORM, SPEC. INP (BGOVPOV.m:285-286, parsed :298-303):
    #   VPOV IEN[1] ^ Visit IEN[2] ^ Problem IEN[3] ^ Patient IEN[4] ^
    #   Prov Text[5] ^ Descriptive CT[6] ^ SNOMED CT[7] ^ ICD code[8] ^
    #   Primary/Secondary[9] ^ Provider IEN[10] ^ asthma control[11] ^
    #   norm/abn[12] ^ laterality[13] ^ fracture[14]
    # INJ (BGOVPOV.m:288): Cause DX[1]^Injury Code[2]^Injury Place[3]^
    #   First/Revisit[4]^Injury Dt[5]^Onset Date[6]
    DataMapper.define(:pov_set) do |m|
      m.rpc "BGOVPOV SET"
      m.context VUECENTRIC
      m.scalar :result
    end

    # BGOVPOV DEL — DEL^BGOVPOV(RET,VPOV,PROB) (BGOVPOV.m:196-205). With
    # PROB, the visit is first taken off that problem's visit multiple
    # (#9000011.14); then VFDEL^BGOUTL2 checks the visit (CHKVISIT^BGOUTL)
    # and deletes the V POV (BGOUTL2.m:208-219). "" on success, else
    # -CODE^text.
    DataMapper.define(:pov_remove) do |m|
      m.rpc "BGOVPOV DEL"
      m.context VUECENTRIC
      m.scalar :result
    end

    # BGOVHF SET — SET^BGOVHF (BGOVHF.m:45). One INP param (BGOVHF.m:44,
    # parsed :48-56,:68):
    #   HF Type IEN[1] ^ V File IEN[2] ^ Visit IEN[3] ^ Severity[4] ^
    #   Provider IEN[5] ^ Quantity[6] ^ Comment[7] ^ Event dt[8]
    DataMapper.define(:health_factor_set) do |m|
      m.rpc "BGOVHF SET"
      m.context VUECENTRIC
      m.scalar :result
    end

    # BGOVUPD SET — SET^BGOVUPD. One INP param:
    #   Action IEN[1] ^ V File IEN[2] ^ DFN[3] ^ Visit String[4] ^
    #   Event dt[5] ^ Provider IEN[6] ^ Delete[7] ^ Reason[8]
    # Answers V UPDATED/REVIEWED IEN ^ Visit IEN, or -n^text.
    DataMapper.define(:clinical_review_set) do |m|
      m.rpc "BGOVUPD SET"
      m.context VUECENTRIC
      m.scalar :result
    end

    # BGOCC GET — GET^BGOCC (BGOCC.m:23). One param, the visit IEN. Per
    # chief complaint a header IEN^DUZ~NAME^LINE COUNT, then that many text
    # lines; read line by line by ChiefComplaint.for_visit.
    DataMapper.define(:chief_complaints) do |m|
      m.rpc "BGOCC GET"
      m.context VUECENTRIC
      m.field 0, :ien
    end

    # BGOCC SET — SET^BGOCC (BGOCC.m:63). One INP param:
    #   Visit IEN[1] ^ V Narrative Text IEN[2] ^ Chief Complaint[3]
    # Answers the V NARRATIVE TEXT IEN, or -n^text.
    DataMapper.define(:chief_complaint_set) do |m|
      m.rpc "BGOCC SET"
      m.context VUECENTRIC
      m.scalar :result
    end

    # BGOVUPD GET — GET^BGOVUPD with DFN ^ Visit IEN. Rows:
    #   IEN ^ ACTION IEN~ACTION ^ KIND ^ VISIT DATE ^ DATE ENTERED ^
    #   ENTERED BY ^ EVENT DATE ^ ENCOUNTER PROVIDER
    DataMapper.define(:clinical_reviews) do |m|
      m.rpc "BGOVUPD GET"
      m.context VUECENTRIC
      m.field 0, :ien,                :integer
      m.field 1, :action
      m.field 2, :kind
      m.field 3, :visit_date
      m.field 4, :entered_at
      m.field 5, :entered_by
      m.field 6, :event_at
      m.field 7, :encounter_provider
    end

    # BGOVEXAM SET — SET^BGOVEXAM (BGOVEXAM.m:106). One INP param
    # (BGOVEXAM.m:103-104, parsed :109-129):
    #   V Exam IEN[1] ^ Exam IEN[2] ^ Visit IEN[3] ^ Provider IEN[4] ^
    #   Result[5] ^ Comment[6] ^ Event Date[7] ^ Location IEN[8] ^
    #   Other Location[9] ^ Historical Flag[10] ^ DFN[11]
    DataMapper.define(:exam_set) do |m|
      m.rpc "BGOVEXAM SET"
      m.context VUECENTRIC
      m.scalar :result
    end

    # BGOVMSR SET — SET^BGOVMSR (BGOVMSR.m:105). One INP param
    # (BGOVMSR.m:104, parsed :108-118):
    #   Visit IEN[1] ^ V File IEN[2] ^ Type[3] ^ Value[4] ^ Date/Time[5]
    # Type accepts the AUTTMSR abbreviation — non-numeric values go through
    # the "B" cross-reference (BGOVMSR.m:115). There is NO units piece:
    # units are fixed by the measurement type (file 9999999.07).
    DataMapper.define(:measurement_set) do |m|
      m.rpc "BGOVMSR SET"
      m.context VUECENTRIC
      m.scalar :result
    end

    # BGOVCPT GET — the patient's V CPT entries (multi-line). INP is
    # DFN ^ max ^ visit ^ type ^ format; DFN alone reads every V CPT on file
    # for the patient, detailed (GET^BGOVCPT: BGOVCPT.m:28-41, G0 :45-47).
    # Row (ARRAY^BGOVCPT: BGOVCPT.m:180-199):
    #   VISIT_DATE (MM/DD/YYYY, $$FMTDATE^BGOUTL) ^ FAC_CODE ^ FAC_NAME ^
    #   CPT ^ CPT_NAME ^ NARRATIVE ^ DX ^ PRIMARY ^ MOD1 ^ MOD2 ^
    #   V_CPT_IEN ^ VISIT_IEN ^ CPT_IEN ^ QUANTITY ^ PROVIDER_NAME ^
    #   TRAN_CODE_IEN ^ ICD0_IEN ^ VISIT_LOCKED ^ V_FILE ("CPT")
    # MOD1/MOD2 are CODE~NAME. Procedure.for_patient parses the date.
    DataMapper.define(:procedure_list) do |m|
      m.rpc "BGOVCPT GET"
      m.context VUECENTRIC
      m.field 0,  :date
      m.field 2,  :facility
      m.field 3,  :cpt_code
      m.field 4,  :cpt_name
      m.field 5,  :name
      m.field 6,  :diagnosis
      m.field 8,  :modifier_1
      m.field 9,  :modifier_2
      m.field 10, :ien
      m.field 11, :visit_ien
      m.field 13, :quantity, :integer
      m.field 14, :provider
    end

    # BEHOENPC SAVE — SAVE^BEHOENPC(DATA,PCC,X,Y), the encounter write
    # VueCentric uses (rpms-rpc#645, #524). PCC is a list of "TYPE^CODE^..."
    # lines (HDR, VST, PRV, POV, CPT, HF, ...); X and Y are "not used (but
    # required)" (BEHOENPC.m:6-10). DATA is 0 when it files, else -n^text.
    DataMapper.define(:encounter_save) do |m|
      m.rpc "BEHOENPC SAVE"
      m.context VUECENTRIC
      m.scalar :result
    end

    # ========================================================================
    # VFC ELIGIBILITY (BGOVIMM*, the immunization component's reads)
    # ========================================================================

    # BGOVIMM GETVFC — GETVFC^BGOVIMM2 (BGOVIMM2.m:157-172; #8994 points the
    # BGOVIMM name at routine BGOVIMM2). One INP param, DFN in piece 1.
    # Reply: IHS-site (Y/N)[1] ^ age[2] ^ default[3]. At an IHS site
    # (DUZ("AG")="I") the default is the label "Am Indian/AK Native" when the
    # patient's beneficiary type (#9000001 field 1111) is 1, else that type's
    # IEN ($$BENTYP^BIUTL11, 0 when unset); elsewhere it is empty. The DFN is
    # not validated: an unknown one answers "Y^<age>^0".
    DataMapper.define(:vfc_default) do |m|
      m.rpc "BGOVIMM GETVFC"
      m.context VUECENTRIC
      m.field 0, :ihs_site
      m.field 1, :age
      m.field 2, :default_label
    end

    # BGOVIMM2 GETELIG — GETELIG^BGOVIMM2 (BGOVIMM2.m:207-216): the ACTIVE
    # rows of BI TABLE ELIGIBILITY CODES (#9002084.83, walked by its "AC"
    # index). Rows: IEN[1] ^ ELIGIBILITY CODE .01[2] ^ LABEL-TEXT OF CODE
    # .02[3] ^ LOCAL TEXT .04[4]. The DFN parameter is unused.
    DataMapper.define(:vfc_eligibility_codes) do |m|
      m.rpc "BGOVIMM2 GETELIG"
      m.context VUECENTRIC
      m.field 0, :ien
      m.field 1, :code
      m.field 2, :label
      m.field 3, :local_text
    end

    # ========================================================================
    # PERSONAL REFUSALS (BGOREF*)
    # ========================================================================
    # BGOREF is the REFUSAL component — despite the name it does NOT write
    # referrals (#217; referral creation is BMC ADD REFERRAL, see
    # RpmsRpc::Referral.add).

    # BGOREF SET — SET^BGOREF (BGOREF.m:8), files ^AUPNPREF (#9000022) via
    # $$REFSET2^BGOUTL2 (BGOREF.m:29). One INP param (BGOREF.m:4-5, parsed
    # :11-20):
    #   Refusal IEN[1] ^ Refusal Type[2] ^ Item IEN[3] ^ Patient IEN[4] ^
    #   Refusal Date[5] ^ Comment[6] ^ Provider IEN[7] ^ Reason[8]
    # Refusal Type is a REFUSAL TYPE (#9999999.73) name, e.g. "IMMUNIZATION"
    # (BGOUTL2.m:76; BGOVIMM2.m:100); Reason is a REFUSAL REASON
    # (#9999999.102) IEN (BGOREF.m:26-27). Returns "" on success
    # (BGOUTL2.m:126-129) or -CODE^text (-1050/-1001 bad patient —
    # BGOREF.m:12-13).
    DataMapper.define(:refusal_set) do |m|
      m.rpc "BGOREF SET"
      m.context VUECENTRIC
      m.scalar :result
    end

    # BGOREF GETREA — GETREA^BGOREF (BGOREF.m:62): SNOMED refusal reasons
    # for a refusal type name (defaults "IMMUNIZATION" — BGOREF.m:67).
    # Rows: IEN[1] ^ TEXT[2] (BGOREF.m:61).
    DataMapper.define(:refusal_reasons) do |m|
      m.rpc "BGOREF GETREA"
      m.context VUECENTRIC
      m.field 0, :ien
      m.field 1, :text
    end

    # ========================================================================
    # NOTIFICATIONS (BEHOXQ, the VueCentric Notifications component)
    # ========================================================================
    # BEHOXQ ALRLIST -> ALRLIST^BEHOXQ (BEHOXQ.m:9-43 on the 9.0 build, BEH
    # 1.1 patch 002008): the signed-on user's alerts in the Kernel ALERT file
    # (#8992), each matched to a handler in #90460.021 that names its patient
    # (OR: XQAID piece 2, TIU: the note's patient, BEH: the DFN= of its
    # XQADATA, :24-25). One row per alert, ordered by patient then delivery
    # (@DATA@(DFN,TOT), :40):
    #   PRIORITY ^ INFO ONLY ^ PATIENT NAME    (HRN) ^ LOCATION ^ TEXT ^
    #   DATE DELIVERED ^ SENDER ^ DFN ^ TYPE ^ ALERT ID ^ CAN DELETE ^ EXTRA
    # The routine's own header (:7-8) names the pieces. An alert with no
    # matching handler is left out (:23). P1 (a DFN) limits the list to that
    # patient and to alerts with none (:12, :28). An alert with no patient has
    # DFN 0 and no name. EXTRA runs to the end of the row and may hold carets
    # (a BEH alert's XQADATA, "PRI=1^INF=0"), so it is not mapped.
    DataMapper.define(:notifications_inbox) do |m|
      m.rpc "BEHOXQ ALRLIST"
      m.context VUECENTRIC
      m.field 0, :priority, :integer
      m.field 1, :info_only, :boolean
      m.field 2, :patient
      m.field 3, :location
      m.field 4, :message
      m.field 5, :delivered_at, :fileman_datetime
      m.field 6, :sender
      m.field 7, :patient_dfn, :integer
      m.field 8, :type
      m.field 9, :alert_id
      m.field 10, :removable, :boolean
    end

    # BEHOXQ ALRPP -> ALRPP^BEHOXQ (BEHOXQ.m:73-76): the Notifications tab's
    # delete. It finds the alert's handler in #90460.021 (ALRIEN, :78-85) and
    # runs its PROCESS code: DEL^ORB3FUP1 for an OR alert, BEHDEL^BEHOXQ for a
    # BEH one (DELETE^XQALERT for DUZ). It answers the handler's IEN, 0 when
    # none matched; the IEN says nothing about whether anything was deleted.
    DataMapper.define(:notifications_remove) do |m|
      m.rpc "BEHOXQ ALRPP"
      m.context VUECENTRIC
      m.scalar :handler, :integer
    end

    # BEHOXQ FORWARD -> FORWARD^BEHOXQ (BEHOXQ.m:56-59): FORWARD^XQALFWD(alerts,
    # users, "A", comment), Kernel's supported forward (ICR #3009). It answers
    # 0 whatever happened.
    DataMapper.define(:notifications_forward) do |m|
      m.rpc "BEHOXQ FORWARD"
      m.context VUECENTRIC
      m.scalar :result, :integer
    end

    # BEHOXQ ALRMSG -> ALRMSG^BEHOXQ (BEHOXQ.m:46-54): the forwarding comment
    # (when there is one) and a blank line, then the alert's long text
    # (GETLONG^XQALGUI), for DUZ's copy of the alert.
    DataMapper.define(:notifications_message) do |m|
      m.rpc "BEHOXQ ALRMSG"
      m.context VUECENTRIC
      m.text_blob :text
    end

    # NOTE: immunization refusals file through BGOREF SET (:refusal_set)
    # with type "IMMUNIZATION". The former :immunization_refusal_save
    # binding, BGOREP SET, writes REPRODUCTIVE FACTORS (^AUPNREP —
    # BGOREP.m:62-87; it errors on male patients at :86) and is not
    # modeled here (#217).

    # (Clinical reminders: BGOTRG GETSUM is the triage summary, GETSUM^BGOTRG
    # (BGOTRG.m:5-158), and carries no reminder data; the reminder read is
    # :reminders_applicable in stock_vista.rb, ORQQPXRM REMINDERS APPLICABLE,
    # #238.)

    # ========================================================================
    # SCHEDULING (BSDX — Clinical Scheduling for Windows)
    # ========================================================================
    #
    # BSDX RPCs are BMX GLOBAL-ARRAY (recordset) RPCs: over the wire the first
    # response row is a fixed-width column header (e.g. "I00020APPOINTMENTID^
    # T00020ERRORID") and subsequent rows are the caret-delimited data. The
    # mappings below target the single DATA row — the client/gateway is
    # responsible for stripping the header row. RPC
    # names and entry points are taken verbatim from the live #8994 REMOTE
    # PROCEDURE registry dump; parameter shapes from the BSDX07/08/25/31
    # routine entry points in FOIA-RPMS.
    #
    # openrpms#366 (the YDB releases lacking the #8994 registry) closed
    # 2026-08-23: ^XWB is force-included in the export and its absence fails the
    # build.

    # BSDX ADD NEW APPOINTMENT — APPADD^BSDX07 → $$MAKE^BSDAPI (updates ^SC +
    # ^BSDXAPPT / 9002018.4). Recordset data row: APPOINTMENTID^ERRORID.
    # Success => APPOINTMENTID > 0 and ERRORID empty; failure => "0^<message>".
    # Params (order per APPADD): START^END^DFN^RESOURCE_NAME^LENGTH_MINUTES^
    #   NOTE^ACCESS_TYPE_ID (numeric IEN or literal "WALKIN")^CHART_REQUEST_FLAG.
    DataMapper.define(:scheduling_add_appointment) do |m|
      m.rpc "BSDX ADD NEW APPOINTMENT"
      m.field 0, :appointment_id, :integer
      m.field 1, :error
    end

    # BSDX CANCEL APPOINTMENT — APPDEL^BSDX08 → $$CANCEL^BSDAPI. Recordset data
    # row is the single ERRORID column: empty => success, "<message>" => error.
    # Params: BSDX_APPOINTMENT_IEN^TYPE ("C" clinic-cancelled | "PC" patient-
    #   cancelled)^CANCELLATION_REASON_IEN (409.2)^USER_NOTE.
    DataMapper.define(:scheduling_cancel_appointment) do |m|
      m.rpc "BSDX CANCEL APPOINTMENT"
      m.field 0, :error
    end

    # BSDX UNCANCEL APPT — APPUDEL^BSDX08 (undo a clinic cancellation; patient-
    # cancelled appts cannot be uncancelled). Recordset ERRORID column: empty
    # => success. Params: BSDX_APPOINTMENT_IEN.
    DataMapper.define(:scheduling_uncancel_appointment) do |m|
      m.rpc "BSDX UNCANCEL APPT"
      m.field 0, :error
    end

    # BSDX CHECKIN APPOINTMENT — CHECKIN^BSDX25 (check-in via BSDAPI / ^DGPM
    # check-in node). Recordset header ERRORID^MESSAGE (BSDX25.m:37); the
    # success row is "0^"_MESSAGE (BSDX25.m:74), failures are ERR^BSDX25 text.
    # Params: BSDX_APPOINTMENT_IEN^CHECKIN_DATETIME^CLINIC_CODE^PROVIDER^
    #   ROUTING_SLIP^VISIT_CLASS^VISIT_FORM^OTHER. All 8 must be SENT (empty
    #   ok): BSDXVCL/BSDXVFM/BSDXOG reach APCHK by value with no $G
    #   (BSDX25.m:63) — omitting them <UNDEF>s when the resource links a
    #   hospital location.
    DataMapper.define(:scheduling_checkin_appointment) do |m|
      m.rpc "BSDX CHECKIN APPOINTMENT"
      m.field 0, :error
    end

    # BSDX CHECKOUT APPOINTMENT — CHECKOUT^BSDX25 (check-out via CO^BSDX25A).
    # Recordset header ERRORID; the success row is "0", a failure row is the
    # reason. Params: DFN^APPT_DATETIME^CHECKOUT_DATETIME^BSDX_APPOINTMENT_IEN^VPRV.
    DataMapper.define(:scheduling_checkout_appointment) do |m|
      m.rpc "BSDX CHECKOUT APPOINTMENT"
      m.field 0, :error
    end

    # BSDX CANCEL CHECKOUT APPT — CANCKOUT^BSDX25 (undo a check-out). Recordset
    # header ERRORID; the success row is "0", a failure row is the reason.
    # Params: BSDX_APPOINTMENT_IEN.
    DataMapper.define(:scheduling_cancel_checkout) do |m|
      m.rpc "BSDX CANCEL CHECKOUT APPT"
      m.field 0, :error
    end

    # BSDX NOSHOW — NOSHOW^BSDX31 → $$CANCEL^BSDAPI (sets no-show on ^DPT).
    # Recordset data row: ERRORID^ERRORTEXT. IMPORTANT: the ERRORID column here
    # is a SUCCESS flag with INVERTED polarity vs BSDX ADD — the routine writes
    # "1^" on success and "0^<message>" via its error path. So field 0 == 1
    # means OK; field 0 == 0 with ERRORTEXT means failure.
    # Params: BSDX_APPOINTMENT_IEN^NOSHOW_FLAG (1 = no-show, 0 = clear no-show).
    DataMapper.define(:scheduling_noshow_appointment) do |m|
      m.rpc "BSDX NOSHOW"
      m.field 0, :result, :integer
      m.field 1, :error
    end

    # BSDX SEARCH AVAILABILITY — SEARCH^BSDX24. Availability blocks between two
    # dates for one or more resources. Header (BSDX24.m:99):
    #   T RESOURCENAME ^ D DATE ^ T ACCESSTYPE ^ T COMMENT
    # Despite the D-typed header, the DATE column is EXTERNAL format
    # ("SEP 04, 2026"): the routine runs the internal date through DD^%DT
    # before writing the row (BSDX24.m:116-117). The row ends after ACCESSTYPE
    # with a bare trailing "^" — COMMENT is declared but never populated
    # (TODO at BSDX24.m:123; row write at BSDX24.m:124), so :comment is
    # always nil.
    # Params: RESOURCE_NAMES (pipe-delimited "RES1|RES2")^START^END^
    #   ACCESS_TYPES^AMPM^WEEKDAYS.
    DataMapper.define(:scheduling_availability) do |m|
      m.rpc "BSDX SEARCH AVAILABILITY"
      m.field 0, :resource_name
      m.field 1, :date, :external_date
      m.field 2, :access_type
      m.field 3, :comment
    end

    # BSDX ALL APPOINTMENTS — APBLKALL^BSDX05. All appointments across resources
    # in a date range. Header (BSDX05.m:65): D START_TIME ^ D END_TIME ^
    #   I PAT_ID ^ T RES_NAME.
    # Despite the D-typed header, START_TIME/END_TIME are EXTERNAL datetimes
    # ("SEP 04, 2026 09:00"): STCOMM^BSDX05 runs X ^DD("DD") and translates
    # the "@" to a space (BSDX05.m:100-101). RES_NAME is appended per row by
    # GATHER^BSDX05 (BSDX05.m:76). Params: START_DATE^END_DATE.
    DataMapper.define(:scheduling_all_appointments) do |m|
      m.rpc "BSDX ALL APPOINTMENTS"
      m.field 0, :start_time, :external_datetime
      m.field 1, :end_time,   :external_datetime
      m.field 2, :patient_dfn, :integer
      m.field 3, :resource_name
    end

    # BSDX HOSPITAL LOCATION — HOSPLOC^BSDX32. Active clinics from ^SC (file 44).
    # Header (authoritative): I HOSPITAL_LOCATION_ID ^ T HOSPITAL_LOCATION ^
    #   T DEFAULT_PROVIDER ^ T STOP_CODE_NUMBER ^ D INACTIVATE_DATE ^
    #   D REACTIVATE_DATE. Params: (none).
    # Both dates come from $$GET1^DIQ with no "I" flag (BSDX32.m:35-36), so
    # they are EXTERNAL ("JAN 15, 2025"), not FileMan internal (#221). The
    # stop code is GET1^DIQ external too (BSDX32.m:40): the 40.7 NAME
    # ("FAMILY PRACTICE"), not the number.
    DataMapper.define(:scheduling_hospital_location) do |m|
      m.rpc "BSDX HOSPITAL LOCATION"
      m.field 0, :location_ien, :integer
      m.field 1, :location
      m.field 2, :default_provider
      m.field 3, :stop_code
      m.field 4, :inactivate_date, :external_date
      m.field 5, :reactivate_date, :external_date
    end

    # BSDX CLINIC SETUP — CLNSET^BSDX32. Per-clinic scheduling parameters.
    # Header (authoritative): I HOSPITAL_LOCATION_ID ^ T HOSPITAL_LOCATION ^
    #   T CREATE_VISIT ^ T VISIT_SERVICE_CATEGORY ^ T MULTIPLE_CLINIC_CODES_USED?
    #   ^ T VISIT_PROVIDER_REQUIRED ^ T GENERATE_PCCPLUS_FORMS? ^ T MAX_OVERBOOKS.
    # Params: (none).
    DataMapper.define(:scheduling_clinic_setup) do |m|
      m.rpc "BSDX CLINIC SETUP"
      m.field 0, :location_ien, :integer
      m.field 1, :location
      m.field 2, :create_visit
      m.field 3, :visit_service_category
      m.field 4, :multiple_clinic_codes
      m.field 5, :visit_provider_required
      m.field 6, :generate_pccplus_forms
      m.field 7, :max_overbooks, :integer
    end

    # ========================================================================
    # AG PACKAGE REGISTRATION (AGG*, context option AGGRPC)
    # ========================================================================
    #
    # The AG GUI-generation registration write suite. Capture-verified live
    # on bcer-9.0-ydb (rpms-rpc#214); response parsing is custom (a GLOBAL
    # ARRAY of typed records, not caret-per-field), so these mappings carry
    # only the RPC name — RpmsRpc::Agg does the encode/parse and
    # CiaClient#call_rpc_global_array reads the reply to its $C(31) sentinel.
    # Names/registration confirmed in the observed #8994 registry
    # (openrpms/data/observed/broker_8994.txt, per #203/#209).

    # AGG ADD NEW PATIENT — ADD^AGGPTADD (return type GLOBAL ARRAY). Params:
    # window name, DFN ("" = new), $C(28)-delimited NAME=VALUE PARMS. Reply
    # header "I00010RESULT^T00080MESSAGE^I00010DFN"; "1^^DFN" ok / "-1^msg"
    # rejected. Parsed by Agg.
    DataMapper.define(:agg_add_patient) do |m|
      m.rpc "AGG ADD NEW PATIENT"
      m.text_blob :reply
    end

    # AGG WINDOW DATA VALIDATION — VAL^AGGWVAL (return type GLOBAL ARRAY). Params:
    # window name, $C(28)-delimited NAME=VALUE PARMS (the field checked first).
    # Reply header "I00010RESULT^T00100MSG^..."; RESULT -1 is a refusal. Parsed by Agg.
    DataMapper.define(:agg_window_validation) do |m|
      m.rpc "AGG WINDOW DATA VALIDATION"
      m.text_blob :reply
    end

    # AGG GET TEMP PAT HRN — GTMP^AGGPTHRN (return type GLOBAL ARRAY). Params:
    # DFN. Reply header "T00010AGGPTHRN", then the temporary number
    # ("T00001"). Parsed by Agg.temporary_hrn.
    DataMapper.define(:agg_get_temp_pat_hrn) do |m|
      m.rpc "AGG GET TEMP PAT HRN"
      m.text_blob :reply
    end

    # AGG BUILD WINDOW DISPLAY — BLD^AGGWDISP (return type GLOBAL ARRAY). Params:
    # window name, DFN. Reply: a header naming the window's displayed
    # parameters, then one record of their values. Parsed by Agg.window_values.
    DataMapper.define(:agg_build_window_display) do |m|
      m.rpc "AGG BUILD WINDOW DISPLAY"
      m.text_blob :reply
    end

    # AGG UPDATE PATIENT — UPD^AGGPTUPD. Same PARMS convention; DFN required.
    # Reply header "I00010RESULT^T01024ERROR^T01024OTHER_PARMS"; "1^^" ok.
    # Parsed by Agg.
    DataMapper.define(:agg_update_patient) do |m|
      m.rpc "AGG UPDATE PATIENT"
      m.text_blob :reply
    end

    # The window reads and writes RpmsRpc::PatientProfile uses (contacts,
    # languages, other names), beside AGG BUILD WINDOW DISPLAY above. Same GLOBAL ARRAY replies, parsed by Agg.
    #   AGG BUILD WINDOW MULTIPLE     MUL^AGGPTDMG    window, node, DFN, entry
    #   AGG WINDOW TABLE LOOKUP       LKP^AGGWTBLK    file, text, screen
    #   AGG UPDATE ALIASES            ALIAS^AGGPTNAM  DFN, A/D, entry, PARMS
    #   AGG UPDATE LEGAL NAMES        LEGL^AGGPTNAM   DFN, A/D/"", entry, PARMS
    #   AGG UPDATE SPECIAL MULTIPLES  UPD^AGGPOTH     window, DFN, entry, A/D, PARMS
    #   AGG UPDATE A MULTIPLE RECORD  UPD^AGGMLUPD    window, A/D, DFN, entry, PARMS
    #   AGG QUANTUM VALIDATION        QNT^AGGFTVAL    tribe, quantum, membership, its quantum, blood quantum, class, others
    #   AGG PATIENT LANGUAGES         LANG^AGGWOTH    DFN
    {
      agg_window_multiple: "AGG BUILD WINDOW MULTIPLE",
      agg_table_lookup: "AGG WINDOW TABLE LOOKUP",
      agg_update_aliases: "AGG UPDATE ALIASES",
      agg_update_legal_names: "AGG UPDATE LEGAL NAMES",
      agg_update_special_multiples: "AGG UPDATE SPECIAL MULTIPLES",
      agg_update_multiple_record: "AGG UPDATE A MULTIPLE RECORD",
      agg_quantum_validation: "AGG QUANTUM VALIDATION",
      agg_patient_languages: "AGG PATIENT LANGUAGES"
    }.each do |name, rpc|
      DataMapper.define(name) do |m|
        m.rpc rpc
        m.text_blob :reply
      end
    end

    # AGG LOCK PATIENT / AGG UNLOCK PATIENT — LOCK^AGGLOCK / UNLOCK^AGGLOCK
    # (return type GLOBAL ARRAY). Param: DFN. Reply header
    # "I00010RESULT^T00080MESSAGE"; RESULT 1 locked, 0 held elsewhere, -1 no
    # such patient (AGGLOCK.m:27,46-50,91,104-107). Parsed by Agg.editing.
    DataMapper.define(:agg_lock_patient) do |m|
      m.rpc "AGG LOCK PATIENT"
      m.text_blob :reply
    end

    DataMapper.define(:agg_unlock_patient) do |m|
      m.rpc "AGG UNLOCK PATIENT"
      m.text_blob :reply
    end

    # AGG PATIENT EDIT CHECK — CHK^AGGEDCHK. Params: DFN. Reply is the
    # MANDATORY/WARNING completeness battery, header "I00010HIDE_ERROR_NUM^
    # T00030MSG^T00001TYPE^T00030HIDE_WINDOW^T00008HIDE_FIELD^T00050HIDE_TAB^
    # T00001HIDE_KEY". Parsed by Agg.
    DataMapper.define(:agg_patient_edit_check) do |m|
      m.rpc "AGG PATIENT EDIT CHECK"
      m.text_blob :reply
    end

    # CIANBRPC CANRUN — CANRUN^CIANBRPC broker gate. Params: P1 = RPC NAME
    # (the wrapper resolves the file-8994 IEN itself via
    # $$FIND1^DIC(8994,,"QX",RPC) before calling $$CANRUN^CIANBACT with the
    # IEN — CIANBRPC.m:173-175; an IEN argument here would NOT resolve, #225).
    # Scalar "1"/"0": is the RPC in the current context option's RPC
    # multiple. Used by Agg.available? as real registry evidence (#209)
    # without executing the write RPC.
    DataMapper.define(:agg_canrun) do |m|
      m.rpc "CIANBRPC CANRUN"
      m.scalar :can_run
    end
    # ========================================================================
    # BEHAVIORAL HEALTH (AMHG) — rpms-rpc#227
    # ========================================================================

    # AMHG GET VISITS — VISITL^AMHGD (AMHGD.m:10). Visit list for the record
    # selector. One pipe-delimited param, "begin|end|DFN", FileMan dates
    # (#198). Rows arrive NEWEST FIRST: the loop walks ^AMHREC("AE") over
    # INVERSE dates (AMHGD.m:23-26).
    #
    # The header at AMHGD.m:17-18 declares EIGHTEEN columns, the last being
    # T00030DOBI. The row built at AMHGD.m:55 emits SEVENTEEN — AMHDOBI is
    # computed at AMHGD.m:53 and never appended. Do not add an 18th field:
    # the wire has no value for it.
    #
    # Rows are screened per-user by $$ALLOWVI^AMHUTIL(DUZ,AMHIEN)
    # (AMHGD.m:33), so an absent visit is not evidence the visit does not
    # exist — it may be screened from this DUZ.
    DataMapper.define(:amhg_visit_list) do |m|
      m.rpc "AMHG GET VISITS"
      m.field 0,  :ien
      m.field 1,  :visit_date       # internal FileMan date (AMHDT)
      m.field 2,  :display_date     # $$LVDT^AMHGU of the same
      m.field 3,  :pov
      m.field 4,  :axis_v
      m.field 5,  :clinic
      m.field 6,  :activity
      m.field 7,  :visit_type
      m.field 8,  :contact_type
      m.field 9,  :provider
      m.field 10, :signed_marker    # "*" means NOT signed — AMHGD.m:47
      m.field 11, :ehr_flag
      m.field 12, :delete_intakes
      m.field 13, :location
      m.field 14, :group_flag
      m.field 15, :program
      m.field 16, :activity_time
    end

    # AMHG GET VISIT INFORMATION — VI^AMHGDVF (AMHGDVF.m:9). One param: the
    # visit IEN. Twelve fields, header at AMHGDVF.m:16, row at AMHGDVF.m:52.
    #
    # Five columns carry an "IEN~external" pair (R="~", AMHGDVF.m:12):
    # primary_provider, clinic, type_of_contact, encounter_location,
    # community_of_service. Program and appointment_with are external-only —
    # their internal variants are computed at AMHGDVF.m:27 and :45 and then
    # the external value is emitted instead. Splitting is BehavioralHealth's
    # job, not the mapper's.
    #
    # arrival_time is permanently blank: AMHGDVF.m:40 assigns AMHARR="" with
    # the real computation commented out on the same line.
    DataMapper.define(:amhg_visit_information) do |m|
      m.rpc "AMHG GET VISIT INFORMATION"
      m.field 0,  :ien
      m.field 1,  :primary_provider_raw
      m.field 2,  :program
      m.field 3,  :clinic_raw
      m.field 4,  :type_of_contact_raw
      m.field 5,  :arrival_time      # always "" — AMHGDVF.m:40
      m.field 6,  :encounter_date
      m.field 7,  :encounter_location_raw
      m.field 8,  :appointment_with
      m.field 9,  :community_of_service_raw
      m.field 10, :visit
      m.field 11, :ehr_flag
    end

    # AMHG SAVE VISIT — VISIT^AMHGSVF (AMHGSVF.m:11-45). One param, the
    # 16-piece AMHSTR. The reply is a GLOBAL ARRAY: header T00010BMXIEN,
    # then +AMHIEN (AMHGSVF.m:41-44).
    #
    # :ien stays a string. MERR^AMHGU writes one data row
    # "M ERROR|<text>" $C(30) (AMHGU.m:108-120). An integer field would
    # coerce that row to 0, the same value an add failure files
    # (AMHGEVF.m:106-108).
    DataMapper.define(:amhg_save_visit) do |m|
      m.rpc "AMHG SAVE VISIT"
      m.field 0, :ien, :string
    end

    # AMHG CREATE/EDIT VISIT — PCC^AMHGPCC (AMHGPCC.m:10-28). One param,
    # the two-piece AMHSTR: BH record IEN, then the PCC visit IEN. A blank
    # second piece falls back to #9002011 .16 (AMHGPCC.m:17-19). The reply
    # is a GLOBAL ARRAY: header T00030Result, then one row (AMHGPCC.m:25-28).
    # The row is "0~<message>" when EN^AMHBHRU failed, else the internal
    # .16, which may be empty.
    #
    # :row stays a string. MERR^AMHGU writes one data row "M ERROR|<text>"
    # $C(30) and no $C(31) (AMHGU.m:108-120). An integer field would coerce
    # that row, and a blank success row, to 0.
    DataMapper.define(:amhg_create_edit_visit) do |m|
      m.rpc "AMHG CREATE/EDIT VISIT"
      m.field 0, :row, :string
    end

    # AMHG SAVE POV — POV^AMHGSVF (AMHGSVF.m:47-75). One param, the
    # 8-piece AMHSTR. The reply is a GLOBAL ARRAY: header T00030Result,
    # then the echoed record IEN, or AMHER when the last add failed
    # (AMHGSVF.m:71-74). "0~Add POV" is ADDPOV (AMHGEVF.m:17).
    # "0~Add Axis IV" is ADDAXIS4 (AMHGEVF.m:51).
    #
    # :ien stays a string. MERR^AMHGU writes one data row
    # "M ERROR|<text>" $C(30) (AMHGU.m:108-120). An integer field would
    # coerce that row, and "0~Add POV", to 0.
    DataMapper.define(:amhg_save_pov) do |m|
      m.rpc "AMHG SAVE POV"
      m.field 0, :ien, :string
    end

    # AMHG SAVE PROGRESS NOTES — PN^AMHGSVF (AMHGSVF.m:196-219). One
    # param, the 8-piece AMHSTR. Edit only: piece 1 is always "E". The
    # reply is a GLOBAL ARRAY: header then +AMHIEN. :ien stays a string
    # so an "M ERROR|..." row is not coerced to 0.
    DataMapper.define(:amhg_save_progress_notes) do |m|
      m.rpc "AMHG SAVE PROGRESS NOTES"
      m.field 0, :ien, :string
    end

    # AMHG SAVE HEALTH FACTORS — HF^AMHGSVF (AMHGSVF.m:277-305). One
    # param, four pieces. Piece 3 is "*" -joined items of
    # name~level~qty~comment. The reply is header T00030Result, then
    # the record IEN or AMHER ("0~Add Health Factor" / "0~Edit Health
    # Factor", AMHGEVF.m:307,312). :ien stays a string.
    DataMapper.define(:amhg_save_health_factors) do |m|
      m.rpc "AMHG SAVE HEALTH FACTORS"
      m.field 0, :ien, :string
    end

    # -- Visit detail tabs (AMHGDVF unless noted) -----------------------------
    # All take one param: the visit IEN. All emit a typed header + $C(30)-
    # separated rows + a bare $C(31). Single-column responses carry FREE TEXT
    # and are read as raw lines by BehavioralHealth, not caret-split — see the
    # per-mapping notes.

    # ACT^AMHGDVF (AMHGDVF.m:291). Single row. activity_type and
    # local_service_site are "IEN~external" pairs (R="~", AMHGDVF.m:294).
    # interpreter_utilized is blanked when falsy (AMHGDVF.m:311).
    DataMapper.define(:amhg_visit_activity) do |m|
      m.rpc "AMHG GET VISIT ACTIVITY"
      m.field 0, :ien
      m.field 1, :activity_type_raw
      m.field 2, :activity_time
      m.field 3, :flag
      m.field 4, :local_service_site_raw
      m.field 5, :number_served
      m.field 6, :interpreter_utilized
    end

    # AXIS2^AMHGDVF (AMHGDVF.m:55) — despite the name this is the POV
    # (diagnosis) list. Multi-row over ^AMHRPRO("AD",visit).
    #
    # The column named BMXIEN is NOT the record IEN. It is field .01's
    # INTERNAL value (AMHGDVF.m:67) — a pointer to the POV code file. The
    # subfile IEN (AMHPOVI) is never emitted, so these rows cannot be used to
    # address a specific POV entry for update or delete.
    DataMapper.define(:amhg_visit_axis_ii) do |m|
      m.rpc "AMHG GET VISIT AXIS II"
      m.field 0, :code_pointer
      m.field 1, :code
      m.field 2, :narrative
    end

    # AXIS3^AMHGDVF (AMHGDVF.m:76). Single free-text column, multi-row over
    # ^AMHREC(visit,53). Carets are translated to SPACES before transmission
    # ($TR(...,U," "), AMHGDVF.m:88), so the text is caret-safe but any caret
    # the clinician typed is already lost upstream.
    DataMapper.define(:amhg_visit_axis_iii) do |m|
      m.rpc "AMHG GET VISIT AXIS III"
      m.field 0, :text
    end

    # AXIS4^AMHGDVF (AMHGDVF.m:95) — psychosocial stressors, multi-row over
    # ^AMHREC(visit,61). Same BMXIEN caveat as AXIS II: the first column is a
    # pointer into 9002012.9 (AMHGDVF.m:107), not the subfile IEN.
    DataMapper.define(:amhg_visit_axis_iv) do |m|
      m.rpc "AMHG GET VISIT AXIS IV"
      m.field 0, :code_pointer
      m.field 1, :code
      m.field 2, :narrative
    end

    # AXIS5^AMHGDVF (AMHGDVF.m:115). Always exactly one row, even when both
    # values are empty — there is no loop (AMHGDVF.m:123-125).
    DataMapper.define(:amhg_visit_axis_v) do |m|
      m.rpc "AMHG GET VISIT AXIS V"
      m.field 0, :axis_v
      m.field 1, :gaf
    end

    # CC^AMHGDVF (AMHGDVF.m:131). Always exactly one row. The value is the
    # RAW node ^AMHREC(visit,21) with NO caret sanitisation (AMHGDVF.m:140),
    # so a chief complaint containing "^" would split into phantom columns if
    # caret-parsed. Read as a whole line.
    DataMapper.define(:amhg_visit_chief_complaint) do |m|
      m.rpc "AMHG GET VISIT CC"
      m.field 0, :text
    end

    # COMAPP^AMHGDVF (AMHGDVF.m:166). Multi-row over ^AMHREC(visit,81), raw
    # nodes, no caret sanitisation. Read as whole lines.
    DataMapper.define(:amhg_visit_comment_appointment) do |m|
      m.rpc "AMHG GET VISIT COMM APP"
      m.field 0, :text
    end

    # SOAP^AMHGDVF (AMHGDVF.m:146). TWO SOURCES, ONE SHAPE: when piece 10 of
    # ^AMHREC(visit,11) is set the routine delegates to TIU^AMHGDVF2 and
    # returns early (AMHGDVF.m:153-154). Both paths emit the same
    # "T00250Soap" header and $C(30)-separated free-text rows, so callers see
    # one contract — but the text originates from TIU rather than
    # ^AMHREC(visit,31). Raw nodes, no caret sanitisation.
    DataMapper.define(:amhg_visit_soap) do |m|
      m.rpc "AMHG GET VISIT SOAP"
      m.field 0, :text
    end

    # ASSESS^AMHGDINT (AMHGDINT.m:103). Multi-row free text.
    #
    # The parameter is an INTAKE IEN, not a visit IEN, despite the RPC name:
    # the loop walks ^AMHRINTK(ien,41) (AMHGDINT.m:114). A visit IEN yields an
    # empty result rather than an error, because the read is guarded by
    # I $G(AMHIEN) (AMHGDINT.m:113).
    DataMapper.define(:amhg_visit_assessment) do |m|
      m.rpc "AMHG GET VISIT ASSESSMENT"
      m.field 0, :text
    end

    # SCREENN^AMHGDVF3 (AMHGDVF3.m:103).
    #
    # UPSTREAM DEFECT — at most ONE screening is ever returned. AMHI is
    # incremented once at AMHGDVF3.m:157, BEFORE the F I= loop at :161; every
    # matching screening then writes @RETVAL@(AMHI) with no further increment
    # (:162 onward), so each overwrites the last. The survivor is whichever
    # screening is LAST in the fixed list order and has a non-empty result:
    # Alcohol, Depression, IPV/DV, Suicide Risk, Suicide Screening, Unhealthy
    # Drug, SDOH Food, SDOH Housing, SDOH Transportation, SDOH Utilities,
    # SDOH Interpersonal.
    #
    # A visit carrying both a Depression and a Suicide Risk screen therefore
    # reports only Suicide Risk. Do not present this as a complete screening
    # list.
    #
    # The BMXIEN column is the VISIT IEN repeated, not a per-screening id.
    DataMapper.define(:amhg_visit_screening) do |m|
      m.rpc "AMHG GET VISIT SCREENING"
      m.field 0, :visit_ien
      m.field 1, :screening_type
      m.field 2, :result
      m.field 3, :provider_ien
      m.field 4, :provider
      m.field 5, :comment
    end
    # -- Treatment plans -------------------------------------------------------

    # TPL^AMHGD (AMHGD.m:156). One param "begin|end|DFN". Screened per-user by
    # $$ALLOWTP^AMHLETP (AMHGD.m:174), so an empty list means "none visible to
    # this DUZ".
    #
    # BOUNDARY WARNING: the inverse-date adjustments are the REVERSE of
    # VISITL^AMHGD — .0001/.9999 here (AMHGD.m:167-168) against .9999/.0001
    # there (AMHGD.m:23-24). The two RPCs include their range edges
    # differently, so one date range does not select equivalently across both.
    #
    # :problem falls back to the diagnosis node ^AMHPTXP(ien,21,1,0) when
    # field 1101 is empty (AMHGD.m:178), so the column mixes problem text and
    # diagnosis text.
    #
    # Dates here are $$LVDT-formatted for display; TP^AMHGDTP returns the same
    # fields as raw internal FileMan dates.
    DataMapper.define(:amhg_treatment_plan_list) do |m|
      m.rpc "AMHG GET TREATMENT PLANS"
      m.field 0, :ien
      m.field 1, :sort_date          # internal FileMan
      m.field 2, :date_established   # $$LVDT display
      m.field 3, :program
      m.field 4, :status
      m.field 5, :problem
      m.field 6, :provider
      m.field 7, :review_date        # $$LVDT display
      m.field 8, :review_count
      m.field 9, :closed_date        # $$LVDT display
    end

    # TP^AMHGDTP (AMHGDTP.m:11). One param: the plan IEN.
    #
    # Dates are INTERNAL FileMan here, unlike the list above.
    #
    # AMHGDTP.m:29 builds AMHPRGS as an IEN~name pair and :44 emits the plain
    # external AMHPRG instead, so program carries no IEN. designated_provider
    # (:32) and concur_supervisor (:37) are genuine pairs.
    DataMapper.define(:amhg_treatment_plan) do |m|
      m.rpc "AMHG GET TREATMENT PLAN"
      m.field 0,  :ien
      m.field 1,  :date_established
      m.field 2,  :program            # external only — AMHGDTP.m:44
      m.field 3,  :target_date
      m.field 4,  :review_date
      m.field 5,  :date_closed
      m.field 6,  :designated_provider_raw
      m.field 7,  :problem_list
      m.field 8,  :case_admit
      m.field 9,  :concurred_date
      m.field 10, :concur_supervisor_raw
      m.field 11, :dsm4
    end

    # REV^AMHGDTP (AMHGDTP.m:175). Multi-row over ^AMHPTXP(plan,41).
    #
    # BMXIEN is the PLAN ien repeated; BMXIEN2 is the review subfile IEN
    # (AMHDA) — the only addressable identifier on the row (AMHGDTP.m:197).
    #
    # The columns named ReviewProviderComplete / ReviewSupervisorComplete do
    # NOT carry completion status: AMHGDTP.m:193-194 build them as IEN~name
    # pairs. The plain ReviewProvider / ReviewSupervisor columns are the
    # external names only. Reading the *Complete columns as booleans would
    # mark every named reviewer complete.
    DataMapper.define(:amhg_treatment_plan_reviews) do |m|
      m.rpc "AMHG GET TP REVIEW"
      m.field 0, :plan_ien
      m.field 1, :ien                    # BMXIEN2 — the review subfile IEN
      m.field 2, :review_date            # $$LVDT display
      m.field 3, :review_provider_name
      m.field 4, :review_supervisor_name
      m.field 5, :next_review_date       # $$LVDT display
      m.field 6, :review_provider_raw    # IEN~name despite "Complete"
      m.field 7, :review_supervisor_raw  # IEN~name despite "Complete"
    end

    # PPAR^AMHGDTP (AMHGDTP.m:201). Multi-row over ^AMHPTXP(plan,17). BMXIEN
    # is the PLAN ien repeated and AMHDA is never emitted (AMHGDTP.m:215), so
    # a participant row cannot be addressed for edit or delete.
    DataMapper.define(:amhg_treatment_plan_participants) do |m|
      m.rpc "AMHG GET TP PLAN PARTICIPANTS"
      m.field 0, :plan_ien
      m.field 1, :participant
      m.field 2, :relationship
    end

    # NARR^AMHGDTP (AMHGDTP.m:156). Single free-text column, multi-row over
    # ^AMHPTXP(plan,18), raw nodes with no caret sanitisation (:168).
    DataMapper.define(:amhg_treatment_plan_narrative) do |m|
      m.rpc "AMHG GET TP NARRATIVE"
      m.field 0, :text
    end
    # -- Suicide risk forms ----------------------------------------------------

    # SFL^AMHGD (AMHGD.m:235). One param "begin|end|DFN". Screened per-user by
    # $$ALLOW^AMHSFR (AMHGD.m:252) — an empty list means "none visible to this
    # DUZ". Inverse-date adjustments are .0001/.9999 (AMHGD.m:246-247), the
    # same variant as the treatment-plan list and the OPPOSITE of VISITL.
    #
    # :incomplete_marker is "I" when the form is INCOMPLETE and empty when it
    # is complete (AMHGD.m:256) — a presence flag, not a boolean.
    DataMapper.define(:amhg_suicide_form_list) do |m|
      m.rpc "AMHG GET SUICIDE FORMS"
      m.field 0, :ien
      m.field 1, :sort_date          # internal FileMan
      m.field 2, :date               # $$LVDT display
      m.field 3, :local_case_number
      m.field 4, :provider
      m.field 5, :suicidal_behavior
      m.field 6, :incomplete_marker
    end

    # SF^AMHGDSF (AMHGDSF.m:11). One param: the form IEN. Single row.
    #
    # SIXTEEN columns. The header is built across TWO SET statements
    # (AMHGDSF.m:19-20), so any reader that stops at the first sees only
    # eleven and silently drops Lethality through DispositionText.
    #
    # provider, community_where_occurred and disposition are IEN~name pairs
    # (AMHGDSF.m:22, :27, :43). date_of_act is internal FileMan (:24).
    DataMapper.define(:amhg_suicide_form) do |m|
      m.rpc "AMHG GET SUICIDE FORM"
      m.field 0,  :ien
      m.field 1,  :local_case_number
      m.field 2,  :provider_raw
      m.field 3,  :date_of_act
      m.field 4,  :community_where_occurred_raw
      m.field 5,  :relationship_status
      m.field 6,  :employment_status
      m.field 7,  :education
      m.field 8,  :highest_grade
      m.field 9,  :suicidal_behavior
      m.field 10, :previous_attempts
      m.field 11, :lethality
      m.field 12, :location_of_act
      m.field 13, :location_other
      m.field 14, :disposition_raw
      m.field 15, :disposition_text
    end

    # METH^AMHGDSF (AMHGDSF.m:48). Multi-row over ^AMHPSUIC(form,11).
    #
    # ROW COUNT IS NOT METHOD COUNT. Method 7 with recorded drugs emits ONE
    # ROW PER DRUG (AMHGDSF.m:73), so a single method repeats across rows.
    # Any other method emits exactly one row with the drug columns blank
    # (:75-78). BMXIEN is the FORM ien repeated; the method subfile IEN
    # (AMHDA) is never emitted, so rows cannot be grouped or addressed.
    DataMapper.define(:amhg_suicide_form_methods) do |m|
      m.rpc "AMHG GET SUICIDE FORM METHOD"
      m.field 0, :form_ien
      m.field 1, :method
      m.field 2, :method_if_other
      m.field 3, :drug_raw          # IEN~name when present
      m.field 4, :drug_if_other
    end

    # SUB^AMHGDSF (AMHGDSF.m:82). Always emits at least one row: when field
    # .26 is not "2" the routine still writes a row carrying the substance
    # value with blank drug columns (AMHGDSF.m:106-108). An empty result
    # therefore never means "not asked".
    DataMapper.define(:amhg_suicide_form_substances) do |m|
      m.rpc "AMHG GET SUICIDE FORM SUB"
      m.field 0, :form_ien
      m.field 1, :substance
      m.field 2, :drug_raw          # IEN~name when present
      m.field 3, :drug_if_other
    end

    # CF^AMHGDSF (AMHGDSF.m:112). Plain multi-row list over
    # ^AMHPSUIC(form,13). BMXIEN is the form IEN repeated.
    DataMapper.define(:amhg_suicide_form_contributing_factors) do |m|
      m.rpc "AMHG GET SUICIDE FORM CF"
      m.field 0, :form_ien
      m.field 1, :contributing_factor
      m.field 2, :if_other
    end

    # ========================================================================
    # PATIENT REGISTRATION GUI (AGG*)
    # ========================================================================

    # AGG LOOKUP PATIENTS — FND^AGGPTLKP. The IHS division-aware patient
    # lookup: unlike stock ORWPT LIST ALL it screens on the calling user's
    # division via ^AUPNPAT(DFN,41,DUZ(2)) and knows about inactive patients.
    #
    # Caller parameters (AGGPTLKP.m:7, FND(DATA,TEXT,TYPE,ALL,INAC)):
    #   1 TEXT - search text          2 TYPE - search type code, "" = all xrefs
    #   3 ALL  - "1" = all divisions  4 INAC - "1" = include inactive
    # There is no result-limit parameter; see RpmsRpc::Patient.lookup.
    #
    # Typed header (AGGPTLKP.m:174), rows per AGGPTLKP.m:208:
    #   DFN^PATIENT_NAME^HRN^SSN^DOB^DOD^SENS_FLAG^ALIAS^INACTIVE
    # COMM and MOMDN are appended only when the facility's community-display
    # flag is "Y" AND ALL=1 (AGGPTLKP.m:175).
    #
    # :dfn_raw is deliberately a string — an M error can arrive as a data row,
    # and :integer coercion would turn "M ERROR" into a plausible-looking 0.
    DataMapper.define(:patient_lookup_agg) do |m|
      m.rpc "AGG LOOKUP PATIENTS"
      m.field 0,  :dfn_raw
      m.field 1,  :name
      m.field 2,  :hrn
      m.field 3,  :ssn_raw
      m.field 4,  :dob
      m.field 5,  :dod
      m.field 6,  :sens_flag
      m.field 7,  :alias
      m.field 8,  :inactive_raw
      m.field 9,  :community
      m.field 10, :mothers_maiden_name
    end

    # ========================================================================
    # CRS NATIONAL GPRA (BGPG 25 *, context option BGPGRPC; rpms-rpc#920)
    # ========================================================================
    #
    # The Visual CRS RPC interface, registered under BGPGRPC and no other
    # option. Each is a GLOBAL ARRAY with one positional "|"-piece string and
    # a BMX-ADO table reply (typed header, $C(30) after each node, $C(31)
    # end). RpmsRpc::Crs sends and parses them; these mappings carry the RPC
    # name and the option.
    {
      crs_site_parameters: "BGPG 25 GET SITE PARAMETERS",      # SP^BGPXGU
      crs_community_taxonomy_check: "BGPG 25 CHK COMM TAX NTL", # COMCHK^BGPXGUA
      crs_taxonomies: "BGPG 25 GET TAXONOMY",                  # GETTAX^BGPXGT
      crs_indicators: "BGPG 25 GPRA INDICATORS",               # GI^BGPXGT
      crs_national_gpra_queue: "BGPG 25 NATIONAL GPRA RPT NTL", # NTL^BGPXGR
      crs_patient_lists_queue: "BGPG 25 NATIONAL GPRA LISTS",  # NPL^BGPXGR
      crs_report_status: "BGPG 25 CHECK REPORT STATUS",        # CHK^BGPXGU
      crs_report_output: "BGPG 25 GET NATIONAL GPRA"           # ONTL^BGPXGR
    }.each do |mapping, rpc_name|
      DataMapper.define(mapping) do |m|
        m.rpc rpc_name
        m.context "BGPGRPC"
        m.text_blob :reply
      end
    end

    # ========================================================================
    # STOCK WRAPPERS (rpms-rpc#420)
    # ========================================================================

    # BGU MAILMAN MESSAGE — EN^BGUMAIL. BGUARRAY(1)=1 and BGUARRAY(2)="OK"
    # on success (BGUMAIL.m:6). The seed used by the wrapper tests is one
    # caret row RESULT^STATUS; a live type-2 reply is two nodes, and
    # RpmsRpc::Bgu accepts both.
    DataMapper.define(:bgu_mailman_message) do |m|
      m.rpc "BGU MAILMAN MESSAGE"
      m.context VUECENTRIC
      m.field 0, :result
      m.field 1, :status
    end

    # DG SENSITIVE RECORD BULLETIN — NOTICE^DGSEC4. Single value 1 or 0
    # (DGSEC4.m:74-83). Params: DFN^DGOPT^ACTION.
    DataMapper.define(:dg_sensitive_bulletin) do |m|
      m.rpc "DG SENSITIVE RECORD BULLETIN"
      m.scalar :result
    end

    # ORWU DT — DT^ORWU. One FileMan value, or -1 from ^%DT (ORWU.m:4-7).
    # Params: X^%DT. The wrapper treats -1 as no datetime.
    DataMapper.define(:orwu_dt) do |m|
      m.rpc "ORWU DT"
      m.scalar :fileman_datetime
    end
    # The immunization component's registry reads (BGOVIMM;
    # RpmsRpc::Immunization, immunization_registry.rb). The build lists them in
    # CIAV VUECENTRIC only, so each binds it (ADR 0011). Each answers lines.
    {
      immunization_contraindications: "BGOVIMM GETCONT",   # GETCONT^BGOVIMM2: ien^name, active #9002084.81 only
      immunization_state_forecaster_on: "BGOVIMM5 FOREON", # FOREON^BGOVIMM5: 1 unless BGO IMM REGISTRY ON turns it off
      immunization_state_forecast_run: "BGOVIMM5 DTERUN",  # DTERUN^BGOVIMM5: external date, or "No state data found"
      immunization_duplicates_allowed: "BGOVIMM6 DUPALLOW", # DUPALLOW^BGOVIMM6: $D(^BISDV(IMM,0))=1
      immunization_registry_case: "BGOVIMM GETCASE",       # GETCASE^BGOVIMM2: GETS^DIQ of #9002084, or -1083^text
      immunization_state_forecast: "BGOVIMM4 FORECAST"     # FORECAST^BGOVIMM4: due lines, or the reason there are none
    }.each do |name, rpc|
      DataMapper.define(name) do |m|
        m.rpc rpc
        m.context VUECENTRIC
      end
    end

    # ========================================================================
    # COVER SHEET AND CHART CONTEXT (BEHO*; rpms-rpc#957)
    # ========================================================================

    # The reads VueCentric's Cover Sheet components and its chart context
    # objects make, each recorded in a VueCentric session. The build lists them
    # in CIAV VUECENTRIC only, so each binds it (ADR 0011). Each answers lines
    # the API reads itself. Line numbers are the release's routines
    # (bcer-9.0-20261203-78e84d9-ydb).
    {
      # LIST^BEHOARCV(DATA,DFN,UNRL,NOIN) (BEHOARCV.m:5): one row per PATIENT
      # ALLERGIES (#120.8) entry, IEN^REACTANT^SEVERITY^REACTIONS^SIGNABLE^
      # STATUS^INACTIVATED^ALLERGY TYPE; "-1^Unassessable: REASON" first when
      # the assessment is unassessable; "^No ..." when no entry is listed.
      allergy_cover_sheet: "BEHOARCV LIST",
      # LIST^BEHOENCV(DATA,DFN) (BEHOENCV.m:5-7) -> VISITLST^BEHOENCX with LOC
      # -1: the encounter_visit_list rows over the site's search range, then
      # every appointment not checked in.
      cover_sheet_visits: "BEHOENCV LIST",
      # LIST^BEHOPLCV(DATA,DFN,STATUS) (BEHOPLCV.m:5-13) -> LIST^GMPLUTL3:
      # IFN^STATUS^NARRATIVE^ICD^ONSET^MODIFIED^SC^EXPOSURES^PRIORITY^
      # TRANSCRIBED^SNOMED CT CONCEPT^DESIGNATION; "^No problems found." for none.
      problem_cover_sheet: "BEHOPLCV LIST",
      # LIST^BEHORMCV(DATA,DFN,LOC,SRV) (BEHORMCV.m:6-20): each cover-sheet
      # reminder evaluated (MAIN^PXRM), REMINDER IEN^PRINT NAME^DUE^LAST DONE.
      reminder_cover_sheet: "BEHORMCV LIST",
      # LIST^BEHORXCV(DATA,DFN) (BEHORXCV.m:6-20): OCL^PSOORRL's rows, then the
      # outside medications on historical visits (V MEDICATION, ID;E).
      medication_cover_sheet: "BEHORXCV LIST",
      # PTINFO1^BEHOPTCX(DATA,DFN) (BEHOPTCX.m:35-41): ADD^VADPT's STREET 1-3^
      # CITY^STATE^ZIP^COUNTY, then PATIENT (#2) .131^.132^.134^.133.
      patient_address_and_phones: "BEHOPTCX PTINFO1",
      # USERINFO^BEHOUSCX(DATA,USER) (BEHOUSCX.m:4-22): DUZ^NAME^USRCLS^CANSIGN^
      # ISPROVIDER^ORDERROLE^NOORDER^PTMOUT;STMOUT;CNTDN^SRVIEN^SRVNAME.
      user_context: "BEHOUSCX USERINFO",
      # HASKEYS^BEHOUSCX(DATA,KEYS,USR) (BEHOUSCX.m:46-50): 1 or 0 per key of
      # KEYS (^-delimited), in order; a key "@NAME" asks the parameter NAME.
      keys_held: "BEHOUSCX HASKEYS",
      # NEWPERS^BEHOUSCX(DATA,FROM,DIR,KEY,DATE,FLT,CNT) (BEHOUSCX.m:52-71):
      # IEN^NAME of NEW PERSON (#200) entries after FROM on the B index.
      person_names: "BEHOUSCX NEWPERS",
      # CLINLOC^BEHOENCX(DATA,FROM,DIR,MAX,START,END) (BEHOENCX.m:213) ->
      # HOSPLOC (:201-208): IEN^NAME^CLINIC SERVICE CATEGORY of active clinics.
      clinic_locations: "BEHOENCX CLINLOC",
      # ISSTOPCD^BEHOENCX(DATA,LOCIEN,STOPCODE) (BEHOENCX.m:375-377): 1 when the
      # location's STOP CODE NUMBER (#44, 8) has STOPCODE as its AMIS code.
      location_stop_code: "BEHOENCX ISSTOPCD",
      # EXAMCODE^BEHOENP1(DATA,EXAM) (BEHOENP1.m:209-220) -> VXAMR^AUPNCIX:
      # CODE^NAME of each result the exam allows.
      exam_result_codes: "BEHOENP1 EXAMCODE",
      # LOAD^BEHOENP1(DATA,DFN,VIEN) (BEHOENP1.m:5-29): HDR, VST, then one row
      # per V file entry of the patient's visit (GET, :32-44), COM after any
      # with a comment. Nothing for a visit that is not the patient's.
      visit_data_entry: "BEHOENP1 LOAD"
    }.each do |name, rpc|
      DataMapper.define(name) do |m|
        m.rpc rpc
        m.context VUECENTRIC
      end
    end

    # ========================================================================
    # PCC DATA ENTRY CHECKS AND LISTS (BGO*; rpms-rpc#957)
    # ========================================================================

    # The reads VueCentric's BGO components make as a provider enters a
    # visit's problems, purposes of visit, chief complaint and E&M level,
    # each recorded in a VueCentric session. The build lists them in CIAV
    # VUECENTRIC only, so each binds it (ADR 0011). Each answers lines the
    # API reads itself. Line numbers are the release's routines
    # (bcer-9.0-20261203-78e84d9-ydb).
    {
      # GETPL^BGOCC(RET,TYP) (BGOCC.m:99-109): IEN^NAME^BODY LOCATION RELATED
      # of each BGO CHIEF COMPLAINT PICK LIST (#90362.2) entry of TYPE (.02:
      # 1 symptom, 2 disease, 3 request); -1006^text with no type.
      chief_complaint_pick_list: "BGOCC GETPL",
      # NEXTID^BGOPROB(RET,DFN) (BGOPROB.m:24) -> NEXTID^BGOPROB1
      # (BGOPROB1.m:377-383): the facility's ABBRV (#9999999.06 .08),
      # "-", one past the patient's highest problem number there; "" with no
      # abbreviation.
      problem_next_id: "BGOPROB NEXTID",
      # CHKASM^BGOASLK(RET,CODE,SNOMED) (BGOASLK.m:4-9) -> $$CHECK (:10-35):
      # 1 when the SNOMED CT description is in the EHR IPL ASTHMA DXS subset
      # or the ICD code is in the BGP ASTHMA DXS taxonomy, else 0; 0 at a
      # site whose agency is not IHS.
      problem_asthma_check: "BGOASLK CHKASM",
      # DICLASS^BGOASLK(RET,INP) (BGOASLK.m:54-66), registered as BGOPROB GET
      # CLASS: VALUE^OUTPUT VALUE TEXT of each output value (#9001002.911) of
      # the PCC PROBLEM LIST CLASSIFICATION (#9001002.9) named, when ICD ^
      # SNOMED is an asthma diagnosis ($$CHECK); nothing otherwise.
      problem_asthma_classes: "BGOPROB GET CLASS",
      # MAP^BGOPROB2(DATA,LIST) (BGOPROB2.m:5-25): per SNOMED CT concept of
      # LIST, C^CONCEPT, then ~t^N^TEXT, the lines of its ICD-10 map advice
      # ($$I10ADV^BSTSAPI).
      problem_map_advice: "BGOPROB2 MAP",
      # SUBSET^BGOSNLK(RET,INP) (BGOSNLK.m:32-52): TERM^DESCRIPTION ID^
      # CONCEPT ID^ICD^^TERM of each member of the BSTS subset named
      # ($$SUBLST^BSTSAPI), the ICD code from $$CONC^AUPNSICD.
      problem_subset_terms: "BGOSNLK SUBSET",
      # QUALLK^BGOVPOV1(PROMPT,SNOMED,TYPE) (BGOVPOV1.m:196-204): 1 when TYPE
      # is N and the SNOMED CT description is in the EHR IPL PROMPT ABN
      # FINDINGS subset ($$VSBTRMF^BSTSAPI), else 0.
      pov_normal_abnormal_check: "BGOVPOV1 QUALLK",
      # FRAC^BGOVPOV1(CODES,CONCT) (BGOVPOV1.m:205-212): pieces 10 and 11 of
      # $$CONC^BSTSAPI, the fracture's episode letters and NAME|CONCEPT;...
      # of its healing qualifiers; "^" for a concept that is not a fracture.
      pov_fracture_healing: "BGOVPOV1 FRAC",
      # INJURY^BGOVPOV2(RET,SNOMED,VIEN) (BGOVPOV2.m:181-201): 1 when the
      # concept's ICD code is an injury code on the visit's date (ICD10:
      # S, or T below T89, after the ICD-10 date), else 0.
      pov_injury_check: "BGOVPOV2 INJURY",
      # VCLN^BGOUTL(RET,VIEN) (BGOUTL.m:283-287): the AMIS REPORTING STOP
      # CODE (#40.7, 1) of the visit's CLINIC (#9000010 .08); -1003^text for
      # a visit not on file.
      visit_clinic_stop: "BGOUTL VCLN",
      # GETSL^BGOVEM(RET,CLSTOP,SRVTP) (BGOVEM.m:8-58): SERVICE TYPE IEN^TYPE
      # (#90362.25 .01)^LEVEL IENS (;)^PRINT NAME (#90362.251 .02)^ROWS, for
      # the service type the clinic stop selects (BGO E&M SERVICE LEVEL
      # DEFAULT) or names.
      em_service_levels: "BGOVEM GETSL",
      # GETDATA^BGOVEM(RET,IEN,DFN) (BGOVEM.m:60-96): the column names, then
      # CPT^DESCRIPTION^HISTEXAM^COMPLEXITY^APPTIME^AGE^PTTYPE^APPT TIME^CPT
      # IEN of each code of the levels, screened by the patient's age.
      em_codes: "BGOVEM GETDATA"
    }.each do |name, rpc|
      DataMapper.define(name) do |m|
        m.rpc rpc
        m.context VUECENTRIC
      end
    end

    # ========================================================================
    # E-PRESCRIBING REFILL QUEUE (APSPES*; RpmsRpc::RefillRequest, rpms-rpc#959)
    # ========================================================================

    # The refill request component's reads of APSP REFILL REQUESTS
    # (#9009033.91, ^APSPRREQ). The build lists them in CIAV VUECENTRIC only,
    # so each binds it (ADR 0011). Each answers lines; RefillRequest reads them.
    {
      refill_queue: "APSPESG GETLIST",      # GETLIST^APSPESG: one GETITM row per request, a GLOBAL ARRAY
      refill_mapping: "APSPESG GETREC",     # GETREC^APSPESG: 0, then OI;name^qty^days^drug, then d~ and s~ lines
      refill_queue_count: "APSPESG QUEVWCNT", # QUEVWCNT^APSPESG -> QUECHECK^APSPESG3: COUNT^PATIENT FLAG
      refill_status: "APSPES2 RREQSTAT"     # RREQSTAT^APSPES2A: the request's .03 STATUS, empty when not on file
    }.each do |name, rpc|
      DataMapper.define(name) do |m|
        m.rpc rpc
        m.context VUECENTRIC
      end
    end

    # DETAIL^APSPESG1 with FLG unset: the request's HL7 and mapped data as the
    # text DISPHL7^APSPESG1 writes, captured by CAPTURE^CIAUHFS.
    DataMapper.define(:refill_detail) do |m|
      m.rpc "APSPESG1 DETAIL"
      m.context VUECENTRIC
      m.text_blob :report
    end
  end
end
