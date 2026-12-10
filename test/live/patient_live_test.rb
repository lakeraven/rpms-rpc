# frozen_string_literal: true

require_relative "live_helper"
require "date"
require "rpms_rpc/api/patient"
require "rpms_rpc/api/ddr_fileman"

# RpmsRpc::Patient reads against the pinned build (#350): search (ORWPT LIST
# ALL), find (ORWPT SELECT + ORWPT ID INFO), find_by_ssn (ORWPT FULLSSN),
# brief_header (BEHOPTCX PTINFO + BEHOPTPC GETBDP + ORWPT CWAD) and contact
# (DDR GETS ENTRY DATA on PATIENT #2). They replace the mock-backed
# patient_test, patient_brief_header_test and patient_contact_test.
#
# Expected values are the demo seed of the pinned build, read off the wire on
# the 0930 build and moved off the FOIA test patients when openrpms#1221 deleted
# them: DEMO,PATIENT ONE is DFN 4, DEMO,PATIENT TWO is DFN 99902, and the
# synthetic seed patients are DFNs 9900xx. When the seed changes, a spec fails
# and names what it expected; it never skips.
#
# Every RPC here is in CIAV VUECENTRIC, the option sign-on binds, for the provider
# and for the operator alike. These specs read only; they file nothing.
class PatientLiveTest < LiveSpec::Test
  runs_as :provider
  DEMO_TWO = { dfn: 99_902, name: "DEMO,PATIENT TWO", sex: "M", dob: Date.new(1985, 5, 5), ssn: "666050505" }.freeze
  DEMO_ONE = { dfn: 4, name: "DEMO,PATIENT ONE", sex: "F", dob: Date.new(2001, 1, 1), mrn: "99901", sensitive: false }.freeze
  SEED_DFNS = (990_000..990_099)
  PATIENT_FILE = "2"
  HEADER_KEYS = %i[name dob sex mrn age allergy_flag ad_flag primary_provider sensitive].freeze

  # -- search (ORWPT LIST ALL) ------------------------------------------------

  def test_search_lists_the_demo_seed_with_each_patients_own_dfn
    rows = RpmsRpc::Patient.search("DEMO")

    assert_includes rows.map { |r| r.slice(:dfn, :name) }, DEMO_TWO.slice(:dfn, :name)
    assert_includes rows.map { |r| r.slice(:dfn, :name) }, DEMO_ONE.slice(:dfn, :name)
    seed = rows.count { |r| SEED_DFNS.cover?(r[:dfn]) }
    assert_operator seed, :>=, 20, "expected the 9900xx seed patients from DEMO on; got #{seed}: is this the pinned build?"
  end

  # ORWPT LIST ALL is a page of the B index from the text on, not a filter
  # (#352): every name collates at or after the text, in index order.
  def test_search_is_a_page_of_names_in_index_order_from_the_text_on
    rows = RpmsRpc::Patient.search("DEMO,PATIENT T")
    names = rows.map { |r| r[:name] }

    assert_equal DEMO_TWO[:name], names.first
    assert_equal names.sort, names, "rows are not in B-index order"
    names.each { |n| assert_operator n, :>=, "DEMO,PATIENT T", "#{n} sorts before the text" }
    assert(names.any? { |n| !n.start_with?("DEMO,PATIENT T") }, "a page from DEMO,PATIENT T on runs past the names that begin with it")
  end

  def test_search_past_the_last_name_is_empty
    assert_equal [], RpmsRpc::Patient.search("ZZZZZ")
  end

  # LISTALL^ORWPT answers the names AFTER its from-text, so the exact name
  # sent as-is was the one name the page left out (#352). search starts the
  # page just before the text, and the patient heads it.
  def test_search_by_the_exact_name_finds_that_patient
    rows = RpmsRpc::Patient.search(DEMO_TWO[:name])

    refute_empty rows, "the page from #{DEMO_TWO[:name]} on is empty"
    assert_equal DEMO_TWO.slice(:dfn, :name), rows.first
  end

  # Every row on the wire is DFN^NAME^^^^NAME: the RPC sends no sex and no
  # date of birth, which is why :patient_list maps neither (#352). A build
  # that fills piece 3 or 4 fails here and says so.
  def test_list_all_rows_carry_a_dfn_and_a_name_and_no_sex_or_dob
    lines = client.call_rpc_lines("ORWPT LIST ALL", "DEMO", "1")

    refute_empty lines, "ORWPT LIST ALL listed nobody from DEMO on"
    lines.each do |line|
      dfn, name, sex, dob = line.split("^", -1)
      assert_match(/\A\d+\z/, dfn, line)
      refute_empty name.to_s, line
      assert_equal [ "", "" ], [ sex.to_s, dob.to_s ], "this build sends piece 3 or 4: map it in :patient_list (#{line})"
    end
    assert_equal %i[dfn name], RpmsRpc::Patient.search("DEMO").flat_map(&:keys).uniq
  end

  # -- find (ORWPT SELECT merged with ORWPT ID INFO) --------------------------

  def test_find_returns_the_patients_demographics
    found = RpmsRpc::Patient.find(DEMO_TWO[:dfn])

    refute_nil found, "ORWPT SELECT found no patient #{DEMO_TWO[:dfn]}"
    DEMO_TWO.each { |k, v| assert_equal v, found[k], k.to_s }
    assert_equal RpmsRpc::Patient.send(:age_from, DEMO_TWO[:dob]), found[:age], "the age ORWPT SELECT computed"
  end

  # The two RPCs find merges map the same patient independently: SELECT
  # (NAME^SEX^DOB^SSN...) and ID INFO (PID^DOB^SEX^VET^SC%^WARD^RM-BED^NAME).
  # They agree for every seed patient, so a shifted piece in either mapping fails.
  def test_select_and_id_info_agree_for_every_seed_patient
    demo_patients.each do |row|
      dfn = row[:dfn].to_s
      select = RpmsRpc::DataMapper.patient_select.fetch_one(dfn)
      id_info = RpmsRpc::DataMapper.patient_id_info.fetch_one(dfn)
      refute_nil select, "ORWPT SELECT #{dfn}"
      refute_nil id_info, "ORWPT ID INFO #{dfn}"

      assert_equal row[:name], select[:name], "SELECT name for #{dfn}"
      # A sensitive record (DG SECURITY LOG, #38.1) the user is not cleared
      # for: ID INFO answers "*SENSITIVE*" in place of the SSN and the DOB,
      # where SELECT answers both. The demo build has one since
      # bcer-9.0-20261124-60d39b6-ydb (TANGO,MARLOWE).
      masked = id_info[:ssn] == "*SENSITIVE*"
      assert_nil id_info[:dob], "ID INFO masks the DOB of sensitive #{dfn}" if masked
      (masked ? %i[name sex] : %i[name sex dob ssn]).each { |k| assert_equal select[k], id_info[k], "#{k} for #{dfn}" }
      assert_includes %w[M F], select[:sex], "sex for #{dfn}"
      assert_kind_of Date, select[:dob], "dob for #{dfn}"
      assert_match(/\A\d{9}\z/, select[:ssn], "ssn for #{dfn}")
    end
  end

  # IDINFO^ORWPT (ORWPT.m:6-11) answers PID^DOB^SEX^VET^SC%^WARD^RM-BED^NAME
  # (#191). DEMO,PATIENT TWO's reply is "666050505^2850505^M^N^^^^DEMO,PATIENT TWO":
  # piece 4 is the VETERAN flag, not a race code, and pieces 5-7 are empty for
  # an outpatient, so nothing on this wire is a site IEN.
  def test_find_merges_the_veteran_flag_from_id_info
    found = RpmsRpc::Patient.find(DEMO_TWO[:dfn])

    assert_equal "N", found[:veteran], "piece 4 of ORWPT ID INFO is the VETERAN flag"
    %i[sc_percent ward_location room_bed].each { |k| assert_nil found[k], "#{k}: DEMO,PATIENT TWO is an outpatient" }
    refute found.key?(:race_code), "ORWPT ID INFO carries no race code"
    refute found.key?(:site_ien), "ORWPT ID INFO carries no site IEN"
  end

  # One seed patient is admitted: since openrpms#1596 the demo build admits
  # PAPA,BLAIR to DEMO WARD 102-A so the nurse has a unit-dose order to give
  # through BCMA (an older release leaves her an outpatient). Every other seed
  # patient reads with no ward or room-bed, and the veteran flag, when the
  # build has one, is Y or N.
  ADMITTED_SEED = { 990_016 => "DEMO WARD" }.freeze

  def test_id_info_reads_every_seed_patient_as_an_outpatient
    demo_patients.each do |row|
      dfn = Integer(row[:dfn])
      id_info = RpmsRpc::DataMapper.patient_id_info.fetch_one(dfn.to_s)
      assert_includes [ nil, "Y", "N" ], id_info[:veteran], "veteran for #{dfn}"
      if ADMITTED_SEED.key?(dfn) && id_info[:ward_location]
        assert_equal ADMITTED_SEED[dfn], id_info[:ward_location], "the admitted seed patient's ward (#{dfn})"
        refute_nil id_info[:room_bed], "the admitted seed patient's room-bed (#{dfn})"
      else
        assert_nil id_info[:ward_location], "a seed patient is admitted now (#{dfn}): assert its ward"
        assert_nil id_info[:room_bed], "room-bed for #{dfn}"
      end
    end
  end

  def test_find_returns_nil_for_a_dfn_on_no_patient
    assert_nil RpmsRpc::Patient.find(absent_dfn)
  end

  # -- find_by_ssn (ORWPT FULLSSN) --------------------------------------------

  def test_find_by_ssn_finds_the_patient_with_that_ssn
    found = RpmsRpc::Patient.find_by_ssn(DEMO_TWO[:ssn])

    refute_nil found, "ORWPT FULLSSN found nobody for DEMO,PATIENT TWO's SSN"
    assert_equal DEMO_TWO.slice(:dfn, :name, :dob, :ssn), found
  end

  # ORWPT FULLSSN finds nobody for "666-05-0505" sent as given (#352):
  # find_by_ssn strips the punctuation, so the dashed form finds the patient.
  def test_find_by_ssn_finds_the_patient_for_a_dashed_ssn
    dashed = DEMO_TWO[:ssn].sub(/\A(\d{3})(\d{2})(\d{4})\z/, '\1-\2-\3')
    assert_equal "666-05-0505", dashed

    sent_as_given = Array(client.call_rpc_lines("ORWPT FULLSSN", dashed)).reject(&:empty?)
    assert_empty sent_as_given, "this build matches a dashed SSN itself"
    assert_equal DEMO_TWO.slice(:dfn, :name, :dob, :ssn), RpmsRpc::Patient.find_by_ssn(dashed)
  end

  # Every seed patient's SSN, read off ORWPT SELECT, finds that patient.
  def test_find_by_ssn_round_trips_every_seed_patient
    demo_patients.each do |row|
      ssn = RpmsRpc::DataMapper.patient_select.fetch_one(row[:dfn].to_s)[:ssn]
      found = RpmsRpc::Patient.find_by_ssn(ssn)
      refute_nil found, "find_by_ssn found nobody for the SSN of #{row[:dfn]}"
      assert_equal row.slice(:dfn, :name), found.slice(:dfn, :name)
    end
  end

  # -- brief_header (BEHOPTCX PTINFO + BEHOPTPC GETBDP + ORWPT CWAD) ---------

  def test_brief_header_projects_the_chart_banner
    header = RpmsRpc::Patient.brief_header(DEMO_ONE[:dfn])

    refute_nil header, "no chart banner for #{DEMO_ONE[:name]}"
    assert_equal HEADER_KEYS.sort, header.keys.sort, "the issue #60 contract"
    DEMO_ONE.except(:dfn).each { |k, v| assert_equal v, header[k], k.to_s }
    assert_equal RpmsRpc::Patient.send(:age_from, DEMO_ONE[:dob]), header[:age]
  end

  # DEMO,PATIENT ONE's CWAD is "WA": allergies yes, advance directive no. No
  # seed patient has a directive (D) or a designated primary provider
  # (GETBDP is empty for all of them), so those are asserted absent here.
  def test_brief_header_flags_come_from_cwad
    header = RpmsRpc::Patient.brief_header(DEMO_ONE[:dfn])

    assert_equal true, header[:allergy_flag]
    assert_equal false, header[:ad_flag]
    assert_nil header[:primary_provider], "a seed patient has a primary provider now: assert it, and GETBDP's precedence"
  end

  def test_brief_header_agrees_with_find_for_every_seed_patient
    demo_patients.each do |row|
      header = RpmsRpc::Patient.brief_header(row[:dfn])
      found = RpmsRpc::Patient.find(row[:dfn])
      refute_nil header, "no chart banner for #{row[:dfn]}"
      # Patient.find takes the DOB from ID INFO, which masks a sensitive
      # record's; the banner (BEHOPTCX PTINFO) does not (see the test above).
      keys = found[:ssn] == "*SENSITIVE*" ? %i[name sex] : %i[name sex dob]
      keys.each { |k| assert_equal found[k], header[k], "#{k} for #{row[:dfn]}" }
      refute_empty header[:mrn].to_s, "MRN for #{row[:dfn]}"
      assert_includes [ true, false ], header[:allergy_flag]
    end
  end

  def test_brief_header_is_nil_for_a_dfn_on_no_patient
    assert_nil RpmsRpc::Patient.brief_header(absent_dfn)
  end

  # Proves ORWPT CWAD (same path brief_header uses) returns allergies without a directive for DEMO ONE.
  def test_patient_cwad_for_demo_one_has_allergy_without_directive
    cwad = RpmsRpc::DataMapper.patient_cwad.fetch_scalar(DEMO_ONE[:dfn].to_s).to_s
    assert_match RpmsRpc::Patient::CWAD_LETTERS, cwad.strip,
                 "ORWPT CWAD must be a CWAD letter scalar, not broker error text"
    assert_includes cwad.strip, "A"
    refute_includes cwad.strip, "D"
  end

  # Proves brief_header runs on the sign-on option and leaves it bound.
  def test_brief_header_leaves_the_callers_context_as_it_found_it
    before = client.current_context
    assert_equal RpmsRpc::CiaClient::SIGNON_CONTEXT, before
    RpmsRpc::Patient.brief_header(DEMO_ONE[:dfn])
    assert_equal before, client.current_context
  end

  # -- contact (DDR GETS ENTRY DATA, #2 .131/.132/.134, #9000001 1801/1802) ---

  # DEMO,PATIENT ONE has a home and a work phone; DEMO,PATIENT TWO has no
  # telecom at all. No patient on the demo build carries a cellular phone, an
  # OTHER PHONE (#9000001 1801) or an email since openrpms#1221 deleted
  # MOUSE,MICKEY M, who carried the OTHER PHONE, so those pieces read empty here.
  def test_contact_reads_the_patients_telecom
    assert_equal(
      { dfn: 4, phone_home: "907-901-0101", phone_work: "907-910-1010", phone_cell: nil, phone_other: nil, email: nil },
      RpmsRpc::Patient.contact(DEMO_ONE[:dfn])
    )
    assert_equal(
      { dfn: 99_902, phone_home: nil, phone_work: nil, phone_cell: nil, phone_other: nil, email: nil },
      RpmsRpc::Patient.contact(DEMO_TWO[:dfn])
    )
  end

  def test_contact_is_nil_for_a_dfn_on_no_patient
    assert_nil RpmsRpc::Patient.contact(absent_dfn)
  end

  private

  # The patients listed from DEMO on: DEMO,PATIENT TWO and the 9900xx seed.
  def demo_patients
    rows = RpmsRpc::Patient.search("DEMO").select { |r| r[:dfn] == DEMO_TWO[:dfn] || SEED_DFNS.cover?(r[:dfn]) }
    assert_operator rows.size, :>=, 20, "too few seed patients from DEMO on: is this the pinned build?"
    rows
  end

  # A DFN with no PATIENT entry, proven per run through FileMan, not through
  # the RPC under test.
  def absent_dfn
    dfn = 999_999
    reply = RpmsRpc::DdrFileman.gets_entry(file: PATIENT_FILE, iens: "#{dfn},", fields: ".01")
    refute_nil reply, "DDR GETS ENTRY DATA gave no reply"
    assert reply[:error], "DFN #{dfn} is a patient on this build: pick another absent DFN"
    dfn
  end
end
