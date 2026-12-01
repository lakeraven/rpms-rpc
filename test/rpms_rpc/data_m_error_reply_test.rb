# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/cia_client"
require_relative "captured_replies"
require_relative "../../tools/rpc_coverage/case_runner"
require_relative "../../tools/rpc_coverage/wire_trace"

# An M error a read answers AS DATA (rpms-rpc#957): under the \x00 ack, with no \x01 flag, either the row
# MERR^AMHGU writes after the typed header row (Client::M_ERROR_ROW), or the table ERR^BGPXGU writes in place
# of a CRS read's whole reply (Client::M_ERROR_TABLE). The client, the conformance case runner and rpc:live's
# wire trace all read a reply through CiaClient.reply_shape, so each calls it an error, and rpc:live's
# evidence no longer records the RPC as answered. Captured replies only.
class DataMErrorReplyTest < Minitest::Test
  PRINTS = "bh-print-displays-m-error"
  CRS = "bgpg-crs"

  # Each captured M error row, by [fixture, capture], with the row reply_shape gives as the error text.
  M_ERRORS = {
    [ PRINTS, "pcc_problem_display" ] =>
      'M ERROR|MUMPS error: "150373090,QUIT^%ZIS6,%YDB-E-IONOTOPEN, Attempt to USE an I/O device which has not been opened <NOTOPEN>"',
    [ PRINTS, "encounter_form" ] => 'M ERROR|MUMPS error: "9,W+2^AMHLEFP2,%SYSTEM-E-ENO9, Bad file descriptor"',
    [ PRINTS, "face_sheet" ] => 'M ERROR|MUMPS error: "9,CPI+1^AG,%SYSTEM-E-ENO9, Bad file descriptor"',
    [ "amhg-reads", "admin_records/1" ] =>
      'M ERROR|MUMPS error: "150373850,ADML+32^AMHGDA,%YDB-E-LVUNDEF, Undefined local variable: AMHPOVE <UNDEFINED>"',
    [ CRS, "taxonomy_check_report_merror" ] =>
      '0|MUMPS error: "150373090,QUIT^%ZIS6,%YDB-E-IONOTOPEN, Attempt to USE an I/O device which has not been opened <NOTOPEN>"'
  }.freeze

  def setup
    RpcCoverage::WireTrace.log.clear
  end

  def test_an_m_error_row_is_an_error_whose_text_is_the_row
    M_ERRORS.each do |(slug, name), row|
      assert_equal [ :error, row.b ], RpmsRpc::CiaClient.reply_shape(CapturedReplies.raw(slug, name)), "#{slug} #{name}"
    end
  end

  def test_the_case_runner_calls_it_a_broker_error_and_rpc_live_records_an_error
    M_ERRORS.each do |(slug, name), row|
      raw = CapturedReplies.raw(slug, name)
      assert_equal [ "broker_error", [], row[0, 160] ], RpcCoverage::Cases.reply(raw), "#{slug} #{name}"
      RpcCoverage::WireTrace.record("AMHG GET FACE SHEET", raw)
      assert_equal({ rpc: "AMHG GET FACE SHEET", reply: :error, detail: row[0, 160] }, RpcCoverage::WireTrace.log.last)
    end
  end

  # The face sheet's reply on CiaClient's own read path: the row raises as the M error it is, never a line.
  def test_the_client_raises_it_as_an_m_error
    client = CapturedReplies::ReplayCiaClient.new("AMHG GET FACE SHEET" => [ CapturedReplies.raw(PRINTS, "face_sheet") ])
    error = assert_raises(RpmsRpc::Client::RpcMError) { client.call_rpc("AMHG GET FACE SHEET", "990017") }
    assert_match(/\AM ERROR\|MUMPS error: "9,CPI\+1\^AG,%SYSTEM-E-ENO9, Bad file descriptor"\z/, error.message)
  end

  # A CRS read's M error table, on the same read path: its row raises as the M error it is.
  def test_the_client_raises_a_crs_m_error_table_as_an_m_error
    raw = CapturedReplies.raw(CRS, "taxonomy_check_report_merror")
    client = CapturedReplies::ReplayCiaClient.new("BGPG 25 GET TAXONOMIES" => [ raw ])
    error = assert_raises(RpmsRpc::Client::RpcMError) { client.call_rpc("BGPG 25 GET TAXONOMIES", "BGPXXTCN|") }
    assert_match(/\A0\|MUMPS error: ".*,QUIT\^%ZIS6,%YDB-E-IONOTOPEN, Attempt to USE an I\/O device/, error.message)
  end

  # CRS data that looks like its error: a queue's refusal is a row that begins "0" ("0^<reason>", or "0" alone
  # for the patient lists), and a report with no lines is its header alone. Each stays data, as does a health
  # summary that prints the engine's error text into its own report.
  def test_crs_refusals_and_a_report_that_prints_an_engine_error_stay_data
    { [ CRS, "queue_national_gpra_unknown_taxonomy/1" ] => "0^INVALID COMMUNITY TAXONOMY IEN PASSED",
      [ CRS, "queue_patient_lists_unknown_taxonomy/1" ] => "\x1e0\x1e",
      [ CRS, "report_output_not_on_file/1" ] => "T00250DATA",
      [ "health-summary", "ihs_type_not_on_file" ] => "-%YDB-E-GVUNDEF" }.each do |(slug, name), words|
      raw = CapturedReplies.raw(slug, name)
      assert_includes raw, words.b, "#{slug} #{name}"
      assert_equal :data, RpmsRpc::CiaClient.reply_shape(raw).first, "#{slug} #{name}"
      assert_equal "answered", RpcCoverage::Cases.reply(raw).first, "#{slug} #{name}"
      assert_equal :data, RpcCoverage::WireTrace.classify(raw).first, "#{slug} #{name}"
    end
  end

  # A Windows Scheduling appointment add that succeeded: its table's header names an ERRORID column, and
  # the word is not the row.
  def test_a_data_reply_that_names_an_error_stays_data
    raw = CapturedReplies.raw("bsdx-scheduling", "add")
    assert_includes raw, "ERRORID"
    assert_equal :data, RpmsRpc::CiaClient.reply_shape(raw).first
    assert_equal [ "answered", [ "I00020APPOINTMENTID^T00020ERRORID", "3^" ], nil ], RpcCoverage::Cases.reply(raw)
    assert_equal :data, RpcCoverage::WireTrace.classify(raw).first
  end

  # Every CIA reply captured in test/fixtures/captured_replies: the only ones the M error row makes an error
  # are the rows above. Any other error carries the broker's \x01 flag, as it did before the rule.
  def test_no_other_captured_reply_reads_as_an_m_error
    m_errors = Dir[File.join(CapturedReplies::DIR, "*.yml")].sort.flat_map do |path|
      slug = File.basename(path, ".yml")
      CapturedReplies.file(slug).fetch("captures").filter_map do |capture|
        next if capture["broker"] == "bmx"

        raw = capture.fetch("raw_return").b
        flagged = raw.byteslice(1..).to_s.include?("\x01".b)
        [ slug, capture["name"] ] if RpmsRpc::CiaClient.reply_shape(raw).first == :error && !flagged
      end
    end
    assert_equal M_ERRORS.keys.sort, m_errors.sort
  end
end
