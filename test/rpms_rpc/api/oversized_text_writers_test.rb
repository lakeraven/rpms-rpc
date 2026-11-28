# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/xwb_client"
require "rpms_rpc/bmx_client"
require "rpms_rpc/api/pov"
require "rpms_rpc/api/procedure"
require "rpms_rpc/api/problem"
require "rpms_rpc/api/e_signature"
require "rpms_rpc/api/scheduling"
require "rpms_rpc/api/registration"
require "rpms_rpc/api/referral"
require "rpms_rpc/api/ddr_fileman"
require "rpms_rpc/api/exam_component"
require "rpms_rpc/api/health_factor"
require "rpms_rpc/api/immunization_refusal"
require "rpms_rpc/api/allergy"
require "rpms_rpc/api/progress_note"
require "rpms_rpc/api/order"
require "rpms_rpc/api/agg"
require "rpms_rpc/api/vital"
require "rpms_rpc/api/measurement"
require "rpms_rpc/api/bgu"
require "rpms_rpc/api/busa"
require "rpms_rpc/api/coverage"

# #472 / #474, panel round 2. A value the wire would mis-frame is refused
# before anything is sent (Client::FrameTooLongError). The write APIs whose own
# contract is a failure hash must answer with that hash, over EVERY client:
# the first round only exercised XWB, so a rescue narrowed to the XWB class
# still passed. APIs whose contract is to raise are not in this file. #480
# brought the rest of the failure-hash writers under the same rule.
class OversizedTextWritersTest < Minitest::Test
  class RecordingSocket
    attr_reader :writes

    def initialize
      @writes = []
    end

    def write(str)
      @writes << str.b
      str.bytesize
    end

    def recv(_n) = ""
    def flush; end
    def close; end
    def closed? = false
    def setsockopt(*); end
  end

  XWB_TEXT = "n" * 1000 # over the 999-byte L-PACK limit
  BMX_TEXT = "n" * 600  # over the 512-byte BMX request cap

  def setup
    @restore = []
    @socket = RecordingSocket.new
  end

  def teardown
    @restore.reverse_each(&:call)
    RpmsRpc.reset!
  end

  def use_xwb
    client = RpmsRpc::XwbClient.new
    install(client)
    "999"
  end

  def use_bmx
    client = RpmsRpc::BmxClient.new
    client.instance_variable_set(:@timeout, 1)
    install(client)
    "512"
  end

  def install(client)
    client.instance_variable_set(:@socket, @socket)
    client.instance_variable_set(:@connected, true)
    RpmsRpc.reset!
    RpmsRpc.configure { |cfg| cfg.client = client }
  end

  def long_for(limit) = limit == "999" ? XWB_TEXT : BMX_TEXT

  # The suite avoids Object#stub (Minitest 6 dropped it): swap a singleton method and put it back.
  def replace_singleton(target, name, &body)
    original = target.method(name)
    target.define_singleton_method(name, &body)
    @restore << -> { target.define_singleton_method(name, original) }
  end

  # The scheduling and referral writes, and the VueCentric-only RPCs (ADR
  # 0011), bind an option first; that round trip is
  # not what these tests are about, so run the block straight through.
  def skip_context_binding
    replace_singleton(RpmsRpc::ContextScope, :scoped) { |_client, _context, &block| block.call }
  end

  # Problem.update and .delete read the problem before writing, to check it is
  # the patient's (rpms-rpc#527); that read is not what these tests are about.
  def skip_problem_ownership_read
    skip_context_binding
    # A singleton stub, removed after, so the private module method is not left public.
    # The patient check answers the problem as this patient's, status A.
    RpmsRpc::Problem.define_singleton_method(:patients_problem) { |dfn, _ien| [ { ".02" => dfn.to_s, ".12" => "A" }, nil ] }
    @restore << -> { RpmsRpc::Problem.singleton_class.remove_method(:patients_problem) }
  end

  def assert_refused(result, limit, text, reason: :error)
    assert_equal false, result[:success]
    assert_match(/#{limit}/, result[reason].to_s, "the failure must name the byte limit")
    refute_includes result[reason].to_s, text, "the text itself must never be echoed"
    assert_empty @socket.writes, "nothing is sent when the value cannot be framed"
  end

  # The shape of the Agg, Registration and Coverage writes: error :frame_too_long
  # and the limit in :message.
  def assert_frame_too_long(result, limit, text)
    assert_equal :frame_too_long, result[:error]
    assert_refused(result, limit, text, reason: :message)
  end

  # Agg binds AGGRPC on the client itself (Agg.in_context), not through ContextScope.
  def skip_agg_context
    RpmsRpc.client.define_singleton_method(:with_context) { |_option, &block| block.call }
  end

  # -- BGO visit-entry writes: the siblings of ExamComponent and HealthFactor --

  def test_exam_component_add_returns_its_failure_shape_over_bmx
    skip_context_binding
    limit = use_bmx
    result = RpmsRpc::ExamComponent.add("8791", "2090060", "77", finding: "NORMAL", narrative: BMX_TEXT)
    assert_refused(result, limit, BMX_TEXT)
    assert_equal({ success: false, ien: nil, raw: nil }, result.slice(:success, :ien, :raw))
  end

  [ [ "xwb", :use_xwb ], [ "bmx", :use_bmx ] ].each do |name, user|
    define_method("test_pov_add_returns_its_failure_shape_over_#{name}") do
      skip_context_binding
      limit = send(user)
      text = long_for(limit)
      result = RpmsRpc::Pov.add("8791", "2090060", "250.00", narrative: text, modifiers: { problem_ien: "77" })
      assert_refused(result, limit, text)
      assert_equal({ success: false, ien: nil, raw: nil }, result.slice(:success, :ien, :raw))
    end

    define_method("test_problem_delete_returns_its_failure_shape_over_#{name}") do
      skip_problem_ownership_read
      limit = send(user)
      text = long_for(limit)
      result = RpmsRpc::Problem.delete("8791", "77", reason: text)
      assert_refused(result, limit, text)
      assert_equal({ success: false, ien: nil, raw: nil }, result.slice(:success, :ien, :raw))
    end

    define_method("test_e_signature_remove_returns_its_failure_shape_over_#{name}") do
      limit = send(user)
      text = long_for(limit)
      result = RpmsRpc::ESignature.remove("5001", "12", reason: text)
      assert_refused(result, limit, text)
      assert_equal({ success: false, raw: nil }, result.slice(:success, :raw))
    end
  end

  # Problem add/update send a list parameter, which the BMX client does not
  # support at all (it raises NotImplementedError before any size check), so
  # only XWB can reach the size refusal.
  def test_problem_add_returns_its_failure_shape_over_xwb
    skip_context_binding
    limit = use_xwb
    result = RpmsRpc::Problem.add("8791", { icd_code: "250.00", location_ien: "1", description: XWB_TEXT })
    assert_refused(result, limit, XWB_TEXT)
    assert_equal({ success: false, ien: nil, raw: nil }, result.slice(:success, :ien, :raw))
  end

  def test_problem_update_returns_its_failure_shape_over_xwb
    skip_problem_ownership_read
    limit = use_xwb
    result = RpmsRpc::Problem.update("8791", "77", { description: XWB_TEXT })
    assert_refused(result, limit, XWB_TEXT)
    assert_equal({ success: false, ien: nil, raw: nil }, result.slice(:success, :ien, :raw))
  end

  # List parameter on OREDITED — BMX cannot frame it (#472); only XWB reaches refusal.
  def test_allergy_save_returns_its_failure_shape_over_xwb
    limit = use_xwb
    allergy = {
      agent: "PENICILLIN",
      agent_pointer: "125;PSNDF(50.6,",
      type: "D",
      nature: "A",
      originator: "42",
      originated_at: "3261015.1045",
      observed_or_historical: "o",
      comments: [ XWB_TEXT ]
    }
    result = RpmsRpc::Allergy.save("8791", allergy)
    assert_equal false, result[:success]
    assert_equal :frame_too_long, result[:error]
    assert_match(/#{limit}/, result[:message].to_s)
    refute_includes result[:message].to_s, XWB_TEXT
    assert_empty @socket.writes, "nothing is sent when the value cannot be framed"
    refute result.key?(:note_ien), "refusal is not a broker success"
  end

  def test_no_known_allergies_returns_its_failure_shape_over_xwb
    limit = use_xwb
    long_dfn = "1" + ("0" * 999)
    result = RpmsRpc::Allergy.no_known_allergies(long_dfn)
    assert_equal false, result[:success]
    assert_equal :frame_too_long, result[:error]
    assert_match(/#{limit}/, result[:message].to_s)
    refute_includes result[:message].to_s, long_dfn
    assert_empty @socket.writes, "nothing is sent when the value cannot be framed"
    refute result.key?(:note_ien), "refusal is not a broker success"
  end

  # ORWDX SAVE sends an ORDIALOG list parameter; BMX cannot frame list params.
  def test_order_save_returns_frame_too_long_failure_shape_over_xwb
    limit = use_xwb
    responses = { [ 4, 1 ] => XWB_TEXT }
    result = RpmsRpc::Order.save("8791", "301", "349", "PSO OERR", responses)

    assert_equal false, result[:success]
    assert_equal :frame_too_long, result[:error]
    assert_match(/#{limit}/, result[:message].to_s)
    refute_includes result[:message].to_s, XWB_TEXT
    assert_empty @socket.writes
  end

  def test_problem_still_raises_for_a_caller_bug
    use_xwb
    assert_raises(ArgumentError) { RpmsRpc::Problem.add("8791", "not a hash") }
  end

  # -- Scheduling: its module contract is { success: false, error: String } --

  [ [ "xwb", :use_xwb ], [ "bmx", :use_bmx ] ].each do |name, user|
    define_method("test_scheduling_add_appointment_answers_with_an_error_hash_over_#{name}") do
      skip_context_binding
      limit = send(user)
      text = long_for(limit)
      result = RpmsRpc::Scheduling.add_appointment(
        patient_dfn: "8791", resource: "CLINIC A", start_time: "3261023.0900",
        end_time: "3261023.0930", length_minutes: 30, note: text
      )
      assert_refused(result, limit, text)
    end

    define_method("test_scheduling_cancel_appointment_answers_with_an_error_hash_over_#{name}") do
      skip_context_binding
      limit = send(user)
      text = long_for(limit)
      result = RpmsRpc::Scheduling.cancel_appointment("55", reason: "3", note: text)
      assert_refused(result, limit, text)
    end
  end

  # -- Registration.update: a refused window keeps the filed_windows report --

  # The first window is answered as filed. The second runs the real
  # Agg.update_patient, whose PARMS the real frame builder refuses, so Agg
  # answers :frame_too_long and update reports the window filed before it (#480).
  [ [ "xwb", :use_xwb, 1000 ], [ "bmx", :use_bmx, 600 ] ].each do |name, user, size|
    define_method("test_registration_update_reports_the_windows_filed_before_a_refused_one_over_#{name}") do
      limit = send(user)
      skip_agg_context
      real = RpmsRpc::Agg.method(:update_patient)
      calls = []
      replace_singleton(RpmsRpc::Agg, :editing) { |**_kw, &block| block.call }
      replace_singleton(RpmsRpc::Agg, :update_patient) do |**kw|
        calls << kw[:window]
        calls.size == 1 ? { success: true } : real.call(**kw)
      end

      result = RpmsRpc::Registration.update("8791", birth_city: "ANYWHERE", address_line1: "a" * size)

      assert_equal [ calls[0] ], result[:filed_windows], "the window filed before the refusal is reported"
      assert_equal calls[1], result[:window]
      assert_frame_too_long(result, limit, "a" * size)
    end
  end

  # A value AG checks goes alone to AG's check before anything is locked, so one
  # over the limit is refused there: nothing locked, nothing filed (#480).
  [ [ "xwb", :use_xwb, 1000 ], [ "bmx", :use_bmx, 600 ] ].each do |name, user, size|
    define_method("test_registration_update_refuses_at_ags_check_before_the_lock_over_#{name}") do
      limit = send(user)
      skip_agg_context
      text = "N" * size

      result = RpmsRpc::Registration.update("8791", name: "REGDEMO,#{text}")

      assert_equal [], result[:filed_windows]
      assert_frame_too_long(result, limit, text)
    end
  end

  # Only the AG edit lock and the context bind are skipped here: Agg.update_patient
  # and Agg.encode_parms run for real, so the PARMS string is built by the
  # production code and then refused by the real XWB/BMX frame builder. Nothing
  # was filed before the refused window, so filed_windows is empty.
  [ [ "xwb", :use_xwb, 1000 ], [ "bmx", :use_bmx, 600 ] ].each do |name, user, size|
    define_method("test_registration_update_refuses_the_real_agg_window_over_#{name}") do
      limit = send(user)
      @socket.writes.clear
      RpmsRpc.client.define_singleton_method(:with_context) { |_option, &block| block.call }
      replace_singleton(RpmsRpc::Agg, :editing) { |**_kw, &block| block.call }

      result = RpmsRpc::Registration.update("8791", address_line1: "a" * size)

      assert_equal false, result[:success]
      assert_equal :frame_too_long, result[:error]
      assert_equal "Address", result[:window]
      assert_equal [], result[:filed_windows]
      assert_match(/#{limit}/, result[:message].to_s)
      refute_includes result[:message].to_s, "a" * 50
      assert_empty @socket.writes, "the real encode_parms -> frame builder path sends nothing"
    end
  end

  def test_registration_update_still_raises_for_an_unknown_attribute
    use_xwb
    assert_raises(ArgumentError) { RpmsRpc::Registration.update("8791", nonsense: "x") }
  end

  # -- #480: the rest of the failure-hash writers ------------------------------

  # Registration.register: AG's check of the SSN is the first call, so an SSN
  # over the limit is refused before the lookup and the add. No patient, no DFN.
  [ [ "xwb", :use_xwb, 1000 ], [ "bmx", :use_bmx, 600 ] ].each do |name, user, size|
    define_method("test_registration_register_answers_before_anything_is_filed_over_#{name}") do
      limit = send(user)
      skip_agg_context
      ssn = "9" * size

      result = RpmsRpc::Registration.register(name: "REGDEMO,UNA", dob: Date.new(1904, 1, 2), sex: "F", ssn: ssn)

      refute result.key?(:dfn), "no patient was created"
      assert_frame_too_long(result, limit, ssn)
    end
  end

  # Each Agg write is one AG call, refused before it is sent.
  AGG_WRITES = {
    "add_patient" => ->(text) { RpmsRpc::Agg.add_patient(params: { "AGGPTLNM" => text }) },
    "update_patient" => ->(text) { RpmsRpc::Agg.update_patient(dfn: "8791", window: "Address", params: { "AGGPTAD1" => text }) },
    "update_aliases" => ->(text) { RpmsRpc::Agg.update_aliases(dfn: "8791", action: "A", params: { "AGGPTALS" => text }) },
    "update_special_multiple" => lambda { |text|
      RpmsRpc::Agg.update_special_multiple(window: "Other Languages", dfn: "8791", entry: "7", action: "A",
                                           params: { "AGGLGOTH" => text })
    },
    "update_multiple_record" => lambda { |text|
      RpmsRpc::Agg.update_multiple_record(window: "Other Tribe", dfn: "8791", action: "A", params: { "AGGOTTRQ" => text })
    }
  }.freeze

  AGG_WRITES.each do |write, call|
    [ [ "xwb", :use_xwb ], [ "bmx", :use_bmx ] ].each do |name, user|
      define_method("test_agg_#{write}_answers_with_its_failure_hash_over_#{name}") do
        limit = send(user)
        skip_agg_context
        text = long_for(limit)
        assert_frame_too_long(call.call(text), limit, text)
      end
    end
  end

  # BEHOVM SAVE sends a list parameter, which BMX does not send at all, so only
  # XWB reaches the size refusal.
  def test_vital_add_returns_its_failure_shape_over_xwb
    skip_context_binding
    limit = use_xwb
    measurements = [ { abbreviation: "BP", value: XWB_TEXT, units: "mmHg" } ]
    result = RpmsRpc::Vital.add("8791", "1;3261023.09;A", measurements, provider_duz: "42", taken_at: Time.new(2026, 10, 23, 9))
    assert_refused(result, limit, XWB_TEXT)
    assert_equal({ success: false, measurement_count: 1, raw: nil }, result.slice(:success, :measurement_count, :raw))
  end

  [ [ "xwb", :use_xwb ], [ "bmx", :use_bmx ] ].each do |name, user|
    define_method("test_measurement_add_returns_its_failure_shape_over_#{name}") do
      skip_context_binding
      limit = send(user)
      text = long_for(limit)
      result = RpmsRpc::Measurement.add("8791", "2090060", "WT", text, units: "lb")
      assert_refused(result, limit, text)
      assert_equal({ success: false, ien: nil, raw: nil }, result.slice(:success, :ien, :raw))
    end

    define_method("test_bgu_mail_returns_its_failure_shape_over_#{name}") do
      skip_context_binding
      limit = send(user)
      text = long_for(limit)
      result = RpmsRpc::Bgu.send_mailman_message(subject: "Clinic note", body: text, group: "TEST GROUP")
      assert_refused(result, limit, text)
      assert_equal({ success: false, status: nil }, result.slice(:success, :status))
    end

    define_method("test_busa_audit_returns_its_failure_shape_over_#{name}") do
      skip_context_binding
      limit = send(user)
      text = long_for(limit)
      result = RpmsRpc::Busa.log_security_audit(category: "R", action: "P", call: "RPC", description: "read", detail: text)
      assert_refused(result, limit, text, reason: :message)
    end

    # The header is the first call, so nothing is filed.
    define_method("test_coverage_add_medicare_answers_before_the_header_is_filed_over_#{name}") do
      skip_context_binding
      limit = send(user)
      text = long_for(limit)
      result = RpmsRpc::Coverage.add_medicare("8791", name: text, number: "1EG4TE5MK73", effective_on: "01/01/2026")
      assert_frame_too_long(result, limit, text)
      assert_equal({ rien: nil, mien: nil }, result.slice(:rien, :mien))
    end

    define_method("test_coverage_add_medicaid_answers_before_the_record_is_filed_over_#{name}") do
      skip_context_binding
      limit = send(user)
      text = long_for(limit)
      result = RpmsRpc::Coverage.add_medicaid("8791", number: text, state_ien: "27", effective_on: "01/01/2026")
      assert_frame_too_long(result, limit, text)
      assert_equal({ record_ien: nil, multiple_ien: nil }, result.slice(:record_ien, :multiple_ien))
    end

    # The insurer pick list is read first (#691); here it lists the insurer.
    define_method("test_coverage_add_private_insurance_answers_with_its_failure_hash_over_#{name}") do
      skip_context_binding
      limit = send(user)
      text = long_for(limit)
      replace_singleton(RpmsRpc::Coverage, :insurers) { |**_kw| [ { ien: "5" } ] }
      result = RpmsRpc::Coverage.add_private_insurance("8791", insurer_ien: "5", policy_holder: text,
                                                               member_number: "A1", effective_on: "01/01/2026")
      assert_frame_too_long(result, limit, text)
    end
  end

  # -- Referral and DdrFileman: hash results with their own error carrier ----

  def test_referral_add_answers_with_a_failure_hash_over_xwb
    skip_context_binding
    limit = use_xwb
    result = RpmsRpc::Referral.add("8791", "1", XWB_TEXT, *Array.new(37, ""))
    assert_refused(result, limit, XWB_TEXT)
    assert_equal({ success: false, raw: nil }, result.slice(:success, :raw))
    assert_kind_of String, result[:error]
  end

  # Over BMX the literal params reach the 512-byte request cap. The XWB-only
  # rescue mutant survived without this (panel round 3).
  def test_referral_add_answers_with_a_failure_hash_over_bmx
    skip_context_binding
    limit = use_bmx
    result = RpmsRpc::Referral.add("8791", "1", BMX_TEXT, *Array.new(37, ""))
    assert_refused(result, limit, BMX_TEXT)
    assert_equal({ success: false, raw: nil }, result.slice(:success, :raw))
    assert_kind_of String, result[:error]
  end

  # XWB only, on purpose: DdrFileman.filer sends a list parameter, which the BMX
  # client refuses with NotImplementedError before any size check, so BMX cannot
  # reach the size refusal (the same reason Problem add/update are XWB only above).
  def test_ddr_filer_answers_with_its_errors_array_over_xwb
    limit = use_xwb
    rows = [ { file: "2", field: ".01", iens: "+1,", value: XWB_TEXT } ]
    result = RpmsRpc::DdrFileman.filer(mode: :add, rows: rows)
    assert_equal false, result[:success]
    assert_equal({}, result[:iens])
    assert_match(/#{limit}/, result[:errors].join(" "))
    refute_includes result[:errors].join(" "), XWB_TEXT
    assert_empty @socket.writes
  end

  # -- The rescue is narrow: only a refused frame becomes a failure hash ------
  # A rescue widened to StandardError (or to the gem's Error / RpcError /
  # ConnectionError) would keep every test above green while swallowing a broker
  # or network failure into { success: false }. Each rescued API family must
  # still let those propagate.
  NON_FRAME_ERRORS = [
    [ "RpcError", -> { RpmsRpc::Client::RpcError.new("broker refused") } ],
    [ "ConnectionError", -> { RpmsRpc::Client::ConnectionError.new("socket lost") } ]
  ].freeze

  RESCUED_FAMILIES = {
    "exam_component" => -> { RpmsRpc::ExamComponent.add("8791", "2090060", "77", finding: "NORMAL", narrative: "ok") },
    "health_factor" => -> { RpmsRpc::HealthFactor.add("8791", "2090060", "55", level: "A", narrative: "ok") },
    "immunization_refusal" => -> { RpmsRpc::ImmunizationRefusal.record("8791", "9", reason_ien: "3", narrative: "ok") },
    "allergy_save" => lambda {
      RpmsRpc::Allergy.save("8791", {
        agent: "PENICILLIN", agent_pointer: "125;PSNDF(50.6,", type: "D", nature: "A",
        originator: "42", originated_at: "3261015.1045", observed_or_historical: "o"
      })
    },
    "allergy_no_known" => -> { RpmsRpc::Allergy.no_known_allergies("8791") },
    "progress_note" => -> { RpmsRpc::ProgressNote.update_text("5001", "ok") },
    "pov" => -> { RpmsRpc::Pov.add("8791", "2090060", "250.00", narrative: "ok", modifiers: { problem_ien: "77" }) },
    "procedure" => -> { RpmsRpc::Procedure.add("8791", "2090060", "99213") },
    "problem_delete" => -> { RpmsRpc::Problem.delete("8791", "77", reason: "ok") },
    "problem_add" => -> { RpmsRpc::Problem.add("8791", { icd_code: "250.00", location_ien: "1", description: "ok" }) },
    "e_signature" => -> { RpmsRpc::ESignature.remove("5001", "12", reason: "ok") },
    "scheduling_add" => lambda {
      RpmsRpc::Scheduling.add_appointment(patient_dfn: "8791", resource: "CLINIC A", start_time: "3261023.0900",
                                          end_time: "3261023.0930", length_minutes: 30, note: "ok")
    },
    "scheduling_cancel" => -> { RpmsRpc::Scheduling.cancel_appointment("55", reason: "3", note: "ok") },
    "referral" => -> { RpmsRpc::Referral.add("8791", "1", "ok", *Array.new(37, "")) },
    "ddr_filer" => -> { RpmsRpc::DdrFileman.filer(mode: :add, rows: [ { file: "2", field: ".01", iens: "+1,", value: "ok" } ]) },
    "registration_update" => -> { RpmsRpc::Registration.update("8791", address_line1: "ok") },
    "order_save" => lambda {
      RpmsRpc::Order.save("8791", "301", "349", "PSO OERR", { [ 4, 1 ] => "92001" })
    },
    "agg_update_patient" => -> { RpmsRpc::Agg.update_patient(dfn: "8791", window: "Address", params: { "AGGPTAD1" => "ok" }) },
    "vital_add" => lambda {
      RpmsRpc::Vital.add("8791", "1;3261023.09;A", [ { abbreviation: "BP", value: "120/80" } ], provider_duz: "42",
                                                                                               taken_at: Time.new(2026, 10, 23, 9))
    },
    "measurement_add" => -> { RpmsRpc::Measurement.add("8791", "2090060", "WT", "180", units: "lb") },
    "bgu_mail" => -> { RpmsRpc::Bgu.send_mailman_message(subject: "ok", body: "ok", group: "TEST GROUP") },
    "busa_audit" => -> { RpmsRpc::Busa.log_security_audit(category: "R", action: "P", call: "RPC", description: "ok", detail: "ok") },
    "coverage_add_medicare" => -> { RpmsRpc::Coverage.add_medicare("8791", name: "ok", number: "ok", effective_on: "01/01/2026") }
  }.freeze

  RESCUED_FAMILIES.each do |family, call|
    NON_FRAME_ERRORS.each do |error_name, build|
      define_method("test_#{family}_lets_a_#{error_name.downcase}_propagate") do
        use_xwb
        skip_context_binding
        replace_singleton(RpmsRpc::Agg, :editing) { |**_kw, &block| block.call }
        client = RpmsRpc.client
        client.define_singleton_method(:with_context) { |_option, &block| block.call }
        error = build.call
        %i[call_rpc call_rpc_lines call_rpc_raw].each do |name|
          client.define_singleton_method(name) { |*_args, **_kw| raise error } if client.respond_to?(name)
        end
        raised = assert_raises(error.class) { instance_exec(&call) }
        assert_same error, raised
      end
    end
  end
end
