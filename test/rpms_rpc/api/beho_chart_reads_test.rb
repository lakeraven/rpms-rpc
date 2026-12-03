# frozen_string_literal: true

require "minitest/autorun"
require "date"
require "rpms_rpc"
require "rpms_rpc/api/allergy"
require "rpms_rpc/api/patient"
require "rpms_rpc/api/encounter"
require "rpms_rpc/api/problem"
require "rpms_rpc/api/reminders"
require "rpms_rpc/api/medication"
require "rpms_rpc/api/authentication"
require "rpms_rpc/api/practitioner"
require "rpms_rpc/api/location"
require "rpms_rpc/api/exam_component"
require_relative "../captured_replies"

# The reads VueCentric's Cover Sheet components and chart context objects
# make, on the replies bcer-9.0-20261203-78e84d9-ydb sent as the provider
# (test/fixtures/captured_replies/beho-chart-reads.yml, recorded as flows),
# replayed through CiaClient's own reads. The round trip is
# test/live/beho_chart_reads_live_test.rb. rpms-rpc#957.
class BehoChartReadsTest < Minitest::Test
  SLUG = "beho-chart-reads"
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

  def test_allergies_on_the_cover_sheet
    assert_equal({ entries: [ { ien: 1, reactant: "PENICILLIN", severity: nil, reactions: [ "HIVES" ], signable: false,
                                status: :signed, inactivated_on: nil, type: "D" } ], unassessable: nil, message: nil },
                 replay("allergy_cover_sheet") { R::Allergy.cover_sheet(99_902) })
    assert_equal [ [ "BEHOARCV LIST", [ "99902", "1", "" ] ] ], CapturedReplies.flow_calls(SLUG, "allergy_cover_sheet")

    active = replay("allergy_cover_sheet_active") { R::Allergy.cover_sheet(4, inactive: false) }
    assert_equal [ { ien: 2, reactant: "BEE POLLEN", severity: nil, reactions: [], signable: false, status: :verified,
                     inactivated_on: nil, type: "D" } ], active[:entries]
    assert_equal [ [ "BEHOARCV LIST", [ "4", "1", "1" ] ] ], CapturedReplies.flow_calls(SLUG, "allergy_cover_sheet_active")

    assert_equal({ entries: [], unassessable: nil, message: "No Allergy Assessment" },
                 replay("allergy_cover_sheet_not_on_file") { R::Allergy.cover_sheet(999_999_999) })
  end

  def test_visits_on_the_cover_sheet
    visits = replay("visits_cover_sheet") { R::Encounter.cover_sheet(99_902) }
    assert_equal [ 13, 12, 1 ], visits.map { |v| v[:visit_ien] }
    assert_equal({ visit_ien: 13, location_ien: 3, location: "DEMO IHS CLINIC", datetime: Time.new(2026, 12, 3, 2, 23),
                   service_category: "A", category: "AMBULATORY", locked: false, provider_ien: nil, provider: nil,
                   standalone: true }, visits.first, "a visit with no provider: its standalone flag comes seventh")
    assert_equal({ visit_ien: 12, location_ien: 10, location: "DEMO PRIMARY CARE", datetime: Time.new(2026, 10, 5, 10),
                   service_category: "A", category: "AMBULATORY", locked: false, provider_ien: 206, provider: "PROFILE,MD",
                   standalone: true }, visits[1])

    many = replay("visits_cover_sheet_many") { R::Encounter.cover_sheet(4) }
    assert_equal many.map { |v| v[:datetime] }.sort.reverse, many.map { |v| v[:datetime] }, "newest first"
    historical = many.find { |v| v[:service_category] == "E" } || flunk("no historical visit")
    assert_equal({ visit_ien: 4, location_ien: nil, location: "Unknown", category: "EVENT (HISTORICAL)", locked: true,
                   provider_ien: 4, provider: "MANAGER,SYSTEM", standalone: true },
                 historical.slice(:visit_ien, :location_ien, :location, :category, :locked, :provider_ien, :provider, :standalone))
  end

  def test_problems_on_the_cover_sheet
    problems = replay("problems_cover_sheet") { R::Problem.cover_sheet(4) }
    assert_equal [ [ "BEHOPLCV LIST", [ "4", "A" ] ] ], CapturedReplies.flow_calls(SLUG, "problems_cover_sheet")
    assert_equal({ ien: 4, status: "A", narrative: "Type 2 diabetes mellitus", icd_code: nil, onset: nil,
                   last_modified: Time.new(2026, 9, 2, 21, 32, 44), service_connected: nil, exposures: nil, acute: false,
                   transcribed: false, snomed_concept: "44054006", snomed_designation: "197761014" }, problems.first,
                 "the routine's ICD-9 lookup answers Invalid Code on an ICD-10 build, so there is no code")
    bronchitis = problems.find { |p| p[:ien] == 3 }
    assert_equal [ "E", "Acute bronchitis", true, "10509002" ], bronchitis.values_at(:status, :narrative, :acute, :snomed_concept)
    assert_equal [], replay("problems_cover_sheet_none") { R::Problem.cover_sheet(999_999_999) }
  end

  def test_reminders_on_the_cover_sheet
    assert_equal([ { ien: 123, name: "Depression Screen", due_date: nil, due_text: "DUE NOW", last_done: nil },
                   { ien: 211, name: "Tobacco Screen", due_date: nil, due_text: "DUE NOW", last_done: nil } ],
                 replay("reminders_cover_sheet") { R::Reminders.cover_sheet(99_902) })
    assert_equal [ [ "BEHORMCV LIST", [ "99902", "", "" ] ] ], CapturedReplies.flow_calls(SLUG, "reminders_cover_sheet")
  end

  def test_medications_on_the_cover_sheet
    assert_equal([ { order_id: "1R;O", kind: :prescription, name: "ASPIRIN", status: "ACTIVE", stop_date: Date.new(2027, 12, 3),
                     refills_remaining: "3", order_ien: 4, last_filled: Date.new(2026, 12, 3), days_supply: "30", quantity: "30",
                     start_date: Date.new(2026, 12, 3), renewal: false },
                   { order_id: "2P;O", kind: :pending, name: "ASPIRIN", status: "PENDING", stop_date: nil, refills_remaining: nil,
                     order_ien: 5, last_filled: nil, days_supply: nil, quantity: "30", start_date: nil, renewal: false } ],
                 replay("medications_cover_sheet") { R::Medication.cover_sheet(99_902) })
    assert_equal [], replay("medications_cover_sheet_none") { R::Medication.cover_sheet(4) }
  end

  def test_address_and_phones
    assert_equal({ street: [ "123 MEADE RIVER ROAD" ], city: "ATQASUK", state: "ALASKA", zip: "99791", county: nil,
                   home_phone: "907-901-0101", work_phone: "907-910-1010", cell_phone: nil, email: nil },
                 replay("address_and_phones") { R::Patient.address_and_phones(4) })
    assert_nil replay("address_and_phones_blank") { R::Patient.address_and_phones(99_902) }, "every piece blank"
  end

  def test_the_user_context
    assert_equal({ duz: 206, name: "PROFILE,MD", order_key: "ORES", can_sign: true, provider: true, order_role: :physician,
                   ordering_disabled: false, primary_timeout: 1800, secondary_timeout: 1800, countdown: 60, service_ien: 3 },
                 replay("user_context") { R::Authentication.user_context })
    assert_equal [ [ "BEHOUSCX USERINFO", [ "" ] ] ], CapturedReplies.flow_calls(SLUG, "user_context")
    other = replay("user_context_other") { R::Authentication.user_context(12) }
    assert_equal [ "DEMO,DOCTOR", nil, false, true, :student, nil ], other.values_at(:name, :order_key, :can_sign, :provider, :order_role, :service_ien),
                 "PROVIDER without ORES orders as a student"
    assert_nil replay("user_context_not_on_file") { R::Authentication.user_context(999_999_999) }
  end

  def test_keys_held
    assert_equal({ "PROVIDER" => true, "ORES" => true, "XUPROGMODE" => false, "@ORWOR DISABLE ORDERING" => false },
                 replay("keys_held") { R::Authentication.keys_held([ "PROVIDER", "ORES", "XUPROGMODE", "@ORWOR DISABLE ORDERING" ]) })
    assert_equal [ [ "BEHOUSCX HASKEYS", [ "PROVIDER^ORES^XUPROGMODE^@ORWOR DISABLE ORDERING" ] ] ],
                 CapturedReplies.flow_calls(SLUG, "keys_held"), "no USR for the signed-on user"
    assert_equal({ "PROVIDER" => true, "ORES" => false }, replay("keys_held_other") { R::Authentication.keys_held(%w[PROVIDER ORES], duz: 12) })
    assert_equal [ [ "BEHOUSCX HASKEYS", [ "PROVIDER^ORES", "12" ] ] ], CapturedReplies.flow_calls(SLUG, "keys_held_other")
  end

  def test_a_page_of_person_names
    assert_equal([ { ien: 211, name: "PROFILE,BH" }, { ien: 213, name: "PROFILE,BHSUP" }, { ien: 209, name: "PROFILE,BILL" },
                   { ien: 215, name: "PROFILE,CM" }, { ien: 216, name: "PROFILE,CRED" } ],
                 replay("names_from") { R::Practitioner.names_from("PROF", max: 5) })
    assert_equal [ [ "BEHOUSCX NEWPERS", [ "PROF", "1", "", "", "AD", "5" ] ] ], CapturedReplies.flow_calls(SLUG, "names_from")
    holders = replay("names_from_key") { R::Practitioner.names_from("", key: "PROVIDER", max: 5) }
    assert_equal [ 12, 203, 4, 202, 211 ], holders.map { |p| p[:ien] }
  end

  def test_a_page_of_clinics
    assert_equal([ { ien: 15, name: "DEMO BEHAVIORAL HEALTH", service_category: nil },
                   { ien: 13, name: "DEMO DIABETES", service_category: nil },
                   { ien: 3, name: "DEMO IHS CLINIC", service_category: "A" } ],
                 replay("clinics") { R::Location.clinics("DEMO", max: 3) })
    assert_equal [ [ "BEHOENCX CLINLOC", [ "DEMO", "1", "3", "", "" ] ] ], CapturedReplies.flow_calls(SLUG, "clinics")
  end

  def test_a_locations_stop_code
    assert replay("stop_code") { R::Location.stop_code?(10, "13") }
    refute replay("stop_code_other") { R::Location.stop_code?(10, "28") }
  end

  def test_an_exams_result_codes
    assert_equal([ { code: "N", name: "NORMAL/NEGATIVE" }, { code: "PO", name: "POSITIVE" }, { code: "RF", name: "REFERRAL NEEDED" } ],
                 replay("result_codes") { R::ExamComponent.result_codes(34) })
    assert_equal [], replay("result_codes_not_on_file") { R::ExamComponent.result_codes(99_999) }
  end

  def test_a_visits_data_entry_load
    load = replay("data_entry") { R::Encounter.data_entry(4, 7) }
    assert_equal({ visit_string: "10;3261016.1744;A;7", inpatient: false, datetime: Time.new(2026, 10, 16, 17, 44),
                   location_ien: 10, location: "DEMO PRIMARY CARE" }, load.except(:items))
    assert_equal [ { type: :provider, ien: 206, name: "PROFILE,MD", primary: true },
                   { type: :provider, ien: 4, name: "MANAGER,SYSTEM", primary: false },
                   { type: :provider, ien: 205, name: "PROFILE,RN", primary: false } ], load[:items].first(3)
    assert_equal({ type: :diagnosis, code: "N39.0", category: nil, narrative: "Acute urinary tract infection |", comment: nil,
                   provider_ien: nil, primary: false }, load[:items][4])
    assert_equal({ type: :procedure, code: nil, category: nil, narrative: nil, comment: nil, provider_ien: 4, quantity: "1",
                   modifiers: nil }, load[:items][5], "the routine looks the CPT up by the pointer's value and finds none")

    vitals = replay("data_entry_vitals") { R::Encounter.data_entry(99_902, 1) }
    assert_equal({ type: :measurement, code: "4", category: nil, narrative: "BP", comment: nil, provider_ien: nil, value: "142/88" },
                 vitals[:items].find { |i| i[:narrative] == "BP" })
    assert_nil replay("data_entry_another_patients_visit") { R::Encounter.data_entry(4, 1) }, "the server answers nothing"
  end

  def test_an_id_that_is_not_a_positive_integer_sends_nothing
    RpmsRpc.configure { |cfg| cfg.client = CapturedReplies::ReplayCiaClient.new({}) }
    assert_nil R::Allergy.cover_sheet("0")
    assert_nil R::Encounter.cover_sheet(-1)
    assert_nil R::Problem.cover_sheet(nil)
    assert_equal [], R::Reminders.cover_sheet("")
    assert_equal [], R::Medication.cover_sheet("1;2")
    assert_nil R::Patient.address_and_phones("4^1")
    assert_nil R::Authentication.user_context("0")
    assert_nil R::Location.stop_code?(10, "13^")
    assert_nil R::ExamComponent.result_codes("0")
    assert_nil R::Encounter.data_entry(4, "7;1")
    assert_equal({}, R::Authentication.keys_held([]))
    assert_raises(ArgumentError) { R::Authentication.keys_held([ "A^B" ]) }
    assert_raises(ArgumentError) { R::Practitioner.names_from("A", max: 0) }
    assert_raises(ArgumentError) { R::Location.clinics("A", max: "x") }
    assert_raises(ArgumentError) { R::Problem.cover_sheet(4, status: :resolved) }
  end
end
