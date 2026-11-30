# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "rpms_rpc"
require "rpms_rpc/api/agg"
require "rpms_rpc/api/ddr_fileman"
require_relative "behavioral_health/amhg_replay"

# Agg.update_legal_names adding a legal name (proc "A", blank RIEN;
# rpms-rpc#627). Each reply is the build's, captured as PROFILE,REG on a
# throwaway container (test/fixtures/captured_replies/agg-legal-name-add.yml):
# DFN 990031's add on 06/15/2026 is row 1, DFN 990032's on the same day row 2.
# The fail-closed cases keep a flow's layout and change one reply in it.
class AggLegalNameAddTest < Minitest::Test
  Agg = RpmsRpc::Agg
  SLUG = "agg-legal-name-add"
  DFN = "990031"
  DFN_B = "990032"
  LOCK = "AGG LOCK PATIENT"
  UNLOCK = "AGG UNLOCK PATIENT"
  GETS = "DDR GETS ENTRY DATA"
  LISTER = "DDR LISTER"
  FILER = "DDR FILER"
  LEGL = "AGG UPDATE LEGAL NAMES"
  DDR_CONTEXT = "CIAV VUECENTRIC"
  ADD = { "AGGLNDTC" => "06/15/2026", "AGGLNMC" => "SYNTH,LEGAL", "AGGLNPRF" => "25", "AGGLGDOC" => "MC-0615" }.freeze
  ADD_OTHER = { "AGGLNDTC" => "06/15/2026", "AGGLNMC" => "SYNTH,OTHER", "AGGLNPRF" => "25" }.freeze

  def teardown
    RpmsRpc.reset!
  end

  # -- the add, as the build answered it ---------------------------------------

  def test_add_locks_reads_the_proof_and_the_rows_files_a_new_row_edits_it_and_unlocks
    replay("add")

    assert_equal({ success: true, ien: 1 }, Agg.update_legal_names(dfn: DFN, proc: "A", rien: "", params: ADD))
    assert_equal CapturedReplies.flow_calls(SLUG, "add"), wire_calls.map { |c| [ c[:rpc], c[:params] ] }
    assert_equal [ Agg::CONTEXT, DDR_CONTEXT, DDR_CONTEXT, DDR_CONTEXT, DDR_CONTEXT, Agg::CONTEXT, Agg::CONTEXT ],
                 wire_calls.map { |c| c[:context] }
  end

  def test_the_filer_adds_at_plus_one_the_callers_date_the_dfn_the_name_the_proof_and_the_document
    replay("add")
    Agg.update_legal_names(dfn: DFN.to_i, proc: "A", rien: nil, params: ADD)

    assert_equal [ "ADD", { 1 => "9000033^.01^+1,^3260615", 2 => "9000033^.02^+1,^990031", 3 => "9000033^.03^+1,^SYNTH,LEGAL",
                            4 => "9000033^.04^+1,^25", 5 => "9000033^.05^+1,^MC-0615" }, "", {} ],
                 call_of(FILER)[:params]
  end

  # The date is the caller's, as its FileMan date, at both ends of %DT's years.
  def test_the_date_is_filed_as_its_fileman_date
    { "01/01/1800" => "1000101", "12/31/2699" => "9991231", "02/29/2024" => "3240229" }.each do |day, fileman|
      replay("add_other")
      assert_equal true, Agg.update_legal_names(dfn: DFN_B, proc: "A", rien: "  ", params: ADD_OTHER.merge("AGGLNDTC" => day))[:success]
      assert_equal "9000033^.01^+1,^#{fileman}", call_of(FILER)[:params][1][1], day
    end
  end

  # DFN 990031 has row 1 on that day; DFN 990032's add on the same day is
  # its own row 2, and the edit is sent for row 2.
  def test_another_patients_add_on_the_same_day_is_a_new_row_and_the_edit_names_it
    replay("add_other")

    assert_equal({ success: true, ien: 2 }, Agg.update_legal_names(dfn: DFN_B, proc: "A", rien: "", params: ADD_OTHER))
    assert_equal CapturedReplies.flow_calls(SLUG, "add_other"), wire_calls.map { |c| [ c[:rpc], c[:params] ] }
    assert_equal [ DFN_B, "", "2", "AGGLNMC=SYNTH,OTHER" ], call_of(LEGL)[:params]
  end

  # The add never sends LEGL a blank RIEN: in every recorded flow each LEGL
  # names the row it edits.
  def test_no_flow_sends_legl_a_blank_rien
    %w[add add_other repeat proof_wrong_type proof_not_on_file unknown_patient edit_proof].each do |flow|
      CapturedReplies.flow_calls(SLUG, flow).select { |rpc, _| rpc == LEGL }.each do |_, params|
        assert_match(/\A[1-9]\d*\z/, params[2], "#{flow}: LEGL names its row")
      end
    end
  end

  # -- a repeat ----------------------------------------------------------------

  def test_a_repeat_on_the_same_day_with_the_same_name_is_legal_name_exists_and_files_nothing
    replay("repeat")

    result = Agg.update_legal_names(dfn: DFN, proc: "A", rien: "", params: ADD.except("AGGLGDOC"))

    assert_equal({ success: false, error: :legal_name_exists, ien: 1 }, result.except(:message))
    assert_equal [ LOCK, GETS, LISTER, UNLOCK ], wire_calls.map { |c| c[:rpc] }
    assert_serialisable result
  end

  # The patient's row on that day with that name is the only repeat: another
  # name, another day, or a row of another patient that the "C" index's
  # partial match lists (DFN 9900310) is a new row.
  def test_another_name_day_or_patient_is_not_a_repeat
    { "another name" => [ { "AGGLNMC" => "SYNTH,LEGALTWO" }, nil ],
      "another day" => [ { "AGGLNDTC" => "06/16/2026" }, nil ],
      "a row of DFN 9900310" => [ {}, "1^3260615^9900310^SYNTH,LEGAL" ] }.each do |label, (change, row)|
      lister = row ? with_lines(raw("repeat/3"), [ "[Data]", row ]) : raw("repeat/3")
      use(script(LOCK => [ raw("repeat/1") ], GETS => [ raw("repeat/2"), raw("add/5") ], LISTER => [ lister ],
                 FILER => [ raw("add/4") ], LEGL => [ raw("add/6") ], UNLOCK => [ raw("add/7") ]))

      result = Agg.update_legal_names(dfn: DFN, proc: "A", rien: "", params: ADD.except("AGGLGDOC").merge(change))

      assert_equal({ success: true, ien: 1 }, result, label)
      assert_equal [ LOCK, GETS, LISTER, FILER, GETS, LEGL, UNLOCK ], wire_calls.map { |c| c[:rpc] }, label
    end
  end

  # -- refusals once locked ----------------------------------------------------

  def test_a_proof_whose_type_has_no_n_or_is_not_on_file_is_proof_unverified_and_files_nothing
    { "proof_wrong_type" => "29", "proof_not_on_file" => "999999" }.each do |flow, proof|
      replay(flow)

      result = Agg.update_legal_names(dfn: DFN, proc: "A", rien: "", params: ADD.merge("AGGLNPRF" => proof))

      assert_equal({ success: false, error: :proof_unverified }, result.except(:message), flow)
      assert_equal [ LOCK, GETS, UNLOCK ], wire_calls.map { |c| c[:rpc] }, flow
      refute result.key?(:written), flow
    end
  end

  def test_an_unknown_patient_is_invalid_dfn_from_the_lock_and_nothing_else_is_sent
    replay("unknown_patient")

    result = Agg.update_legal_names(dfn: 999_999_999, proc: "A", rien: "", params: ADD)

    assert_equal({ success: false, error: :invalid_dfn, message: "Invalid Patient selected" }, result)
    assert_equal [ LOCK ], wire_calls.map { |c| c[:rpc] }
  end

  # A row read that cannot be had whole files nothing: no data section, an
  # error, a continuation, or bytes the client had to repair.
  def test_a_row_read_that_is_not_whole_is_lookup_failed_and_files_nothing
    { "no data section" => [ "%YDB-E-SOMETHING" ], "an error" => [ "[Data]", "[Errors]", "SYNTH" ],
      "a continuation" => [ "[Misc]", "MORE^990031^1", "[Data]" ], "repaired bytes" => [ "[Data]", "1^3260615^990031^SYN\xFF".b ],
      "no reply" => [] }.each do |label, lines|
      use(script(LOCK => [ raw("repeat/1") ], GETS => [ raw("repeat/2") ], LISTER => [ with_lines(raw("repeat/3"), lines) ],
                 UNLOCK => [ raw("repeat/4") ]))

      result = Agg.update_legal_names(dfn: DFN, proc: "A", rien: "", params: ADD)

      assert_equal({ success: false, error: :lookup_failed }, result.except(:message), label)
      assert_equal [ LOCK, GETS, LISTER, UNLOCK ], wire_calls.map { |c| c[:rpc] }, label
    end
  end

  # UPDATE^DIE's refusal, as the build sent it for a row without .04.
  def test_a_filer_refusal_is_filer_failed_with_its_text_and_no_legl
    replay("add", FILER => [ raw("filer_lacks_identifier") ])

    result = Agg.update_legal_names(dfn: DFN, proc: "A", rien: "", params: ADD)

    assert_equal({ success: false, error: :filer_failed }, result.except(:message))
    assert_includes result[:message], "lacks some required identifiers"
    assert_equal [ LOCK, GETS, LISTER, FILER, UNLOCK ], wire_calls.map { |c| c[:rpc] }
  end

  def test_no_reply_from_the_filer_is_nil_and_the_lock_is_released
    replay("add", FILER => [ with_lines(raw("add/4"), []) ])

    assert_nil Agg.update_legal_names(dfn: DFN, proc: "A", rien: "", params: ADD)
    assert_equal [ LOCK, GETS, LISTER, FILER, UNLOCK ], wire_calls.map { |c| c[:rpc] }
  end

  def test_a_filer_success_without_the_new_rien_is_unverified_and_no_legl
    replay("add", FILER => [ with_lines(raw("add/4"), [ "[Data]" ]) ])

    result = Agg.update_legal_names(dfn: DFN, proc: "A", rien: "", params: ADD)

    assert_equal({ success: false, error: :legal_name_unverified, written: :unknown }, result.except(:message))
    assert_equal [ LOCK, GETS, LISTER, FILER, UNLOCK ], wire_calls.map { |c| c[:rpc] }
  end

  # The row stands when AG's edit of it does not answer success for it: the
  # build's -1 for a RIEN no row has, or an ownership read naming another DFN.
  def test_an_edit_that_does_not_answer_success_leaves_the_row_written_with_its_ien
    { "LEGL -1" => { LEGL => [ CapturedReplies.raw("agg-legal-names", "legl_row_not_on_file") ] },
      "owner is another DFN" => { GETS => [ raw("add/2"), with_lines(raw("add/5"), [ "[Data]", "9000033^1^.02^990032^" ]) ] } }
      .each do |label, change|
      replay("add", change)

      result = Agg.update_legal_names(dfn: DFN, proc: "A", rien: "", params: ADD)

      assert_equal({ success: false, error: :legal_name_unstamped, written: true, ien: 1 }, result.except(:message), label)
      assert_match(/proc D/, result[:message], label)
      assert_equal UNLOCK, wire_calls.last[:rpc], label
      assert_serialisable result
    end
  end

  # -- refusals before any RPC -------------------------------------------------

  def test_an_add_needs_the_date_the_name_and_the_proof
    %w[AGGLNDTC AGGLNMC AGGLNPRF].each do |name|
      assert_refused "without #{name}", params: ADD.except(name)
    end
    assert_refused "nothing", params: {}
  end

  def test_an_add_refuses_names_off_the_allowlist_and_a_name_given_twice
    [ "RIEN", "DFN", :RIEN, "AGGLNEBY", "ALIASCK", "BMXSEC" ].each do |name|
      assert_refused "with #{name.inspect}", params: ADD.merge(name => "1")
    end
    assert_refused "AGGLNMC twice", params: ADD.merge(AGGLNMC: "SYNTH,TWICE")
    assert_refused "not a Hash", params: [ [ "AGGLNMC", "SYNTH,LEGAL" ] ]
  end

  def test_an_add_refuses_values_legl_would_not_file_as_asked
    { "AGGLNDTC" => [ "T", "TODAY", "6/15/2026", "02/30/2026", "12/31/2700" ], "AGGLNMC" => [ "@", "AB", "SYNTH^LEGAL", " SYNTH" ],
      "AGGLNPRF" => [ "0", "025", "abc", "1.5", "1" * 16, "" ], "AGGLGDOC" => [ "AB", "A" * 21, "@" ] }.each do |name, values|
      values.each { |bad| assert_refused "#{name} #{bad.inspect}", params: ADD.merge(name => bad) }
    end
    assert_refused "AGGLNPRF as an Integer", params: ADD.merge("AGGLNPRF" => 25)
  end

  def test_a_blank_rien_is_an_add_only_for_proc_a
    [ "D", "" ].each do |proc|
      [ "", nil, "  " ].each do |blank|
        use(script({}))
        result = Agg.update_legal_names(dfn: DFN, proc: proc, rien: blank, params: ADD)
        assert_equal [ false, :invalid_rien ], result.values_at(:success, :error), "proc #{proc.inspect} rien #{blank.inspect}"
        assert_empty wire_calls
      end
    end
  end

  # -- the wire ----------------------------------------------------------------

  # The lock, the reads, the add and the edit run inside one synchronize_wire
  # block of the client's own, so no other caller's frame comes between them.
  def test_the_add_runs_inside_one_synchronize_wire_block
    client = Class.new(AmhgReplay::Client) do
      attr_reader :wire_entries, :inside

      def synchronize_wire(&block)
        @wire_entries = wire_entries.to_i + 1 if @depth.to_i.zero?
        @depth = @depth.to_i + 1
        super
      ensure
        @depth -= 1
      end

      def call_rpc_raw(rpc_name, *params)
        (@inside ||= []) << @depth.to_i.positive?
        super
      end
    end.new(CapturedReplies.flow_script(SLUG, "add"))

    assert_equal({ success: true, ien: 1 }, Agg.update_legal_names(dfn: DFN, proc: "A", rien: "", params: ADD, client: client))
    assert_equal [ true ] * 7, client.inside
    assert_equal 1, client.wire_entries
  end

  def test_the_callers_context_is_restored_after_the_add
    client = replay("add")
    before = client.current_context

    Agg.update_legal_names(dfn: DFN, proc: "A", rien: "", params: ADD)

    assert_equal before, client.current_context
  end

  # -- the proof on an edit ----------------------------------------------------

  def test_an_edit_of_the_proof_reads_the_proof_then_the_owner_then_sends_legl
    replay("edit_proof")

    assert_equal({ success: true, ien: 1 }, Agg.update_legal_names(dfn: DFN, proc: "", rien: 1, params: { AGGLNPRF: "26" }))
    assert_equal CapturedReplies.flow_calls(SLUG, "edit_proof"), wire_calls.map { |c| [ c[:rpc], c[:params] ] }
    assert_equal [ DFN, "", "1", "AGGLNPRF=26" ], call_of(LEGL)[:params]
  end

  def test_an_edit_to_a_proof_the_field_does_not_take_is_proof_unverified_without_legl
    [ raw("proof_wrong_type/2"), raw("proof_not_on_file/2") ].each do |reply|
      use(script(GETS => [ reply ]))

      result = Agg.update_legal_names(dfn: DFN, proc: "", rien: 1, params: { "AGGLNPRF" => "29" })

      assert_equal({ success: false, error: :proof_unverified }, result.except(:message))
      assert_equal [ GETS ], wire_calls.map { |c| c[:rpc] }
    end
  end

  private

  def use(client)
    @client = client
    RpmsRpc.configure { |cfg| cfg.client = client }
    client
  end

  def script(replies) = AmhgReplay::Client.new(replies)

  # A replay client answering one recorded flow, with +changes+ (rpc =>
  # replies) in place of that flow's replies for those RPCs.
  def replay(flow, changes = {})
    use(script(CapturedReplies.flow_script(SLUG, flow).merge(changes)))
  end

  def raw(name) = CapturedReplies.raw(SLUG, name)

  # A DDR reply in a capture's layout: its sequence echo and ack, then each
  # line ended by $C(13).
  def with_lines(capture, lines) = capture.byteslice(0, 2) + lines.map { |line| "#{line.b}\r".b }.join.b

  # The calls that reached the wire (binds left out).
  def wire_calls = @client.calls.reject { |c| c[:rpc] == :create_context }

  def call_of(rpc)
    calls = wire_calls.select { |c| c[:rpc] == rpc }
    assert_equal 1, calls.size, "exactly one #{rpc} call"
    calls.first
  end

  # An add refused before any RPC.
  def assert_refused(label, params:)
    use(script({}))
    result = Agg.update_legal_names(dfn: DFN, proc: "A", rien: "", params: params)
    assert_equal [ false, :invalid_param ], result.values_at(:success, :error), label
    assert_kind_of String, result[:message], label
    assert_empty wire_calls, "#{label}: no RPC may be sent"
    assert_serialisable result
  end

  def assert_serialisable(result)
    assert_equal result[:message], JSON.parse(JSON.generate(result)).fetch("message")
  end
end
