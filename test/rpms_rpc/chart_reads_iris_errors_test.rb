# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require_relative "captured_replies"

# Eight chart reads' error replies from an IRIS build (rpms-rpc#666), captured
# from a throwaway IRIS container for a patient that does not exist and for an
# input that faults inside the routine (tools/captured_replies/iris-chart-read-errors.rb).
# The live specs run on YottaDB, so these are the client's only check of IRIS's
# error frames: a missing patient is answered as data, and an M error is sent
# as an error frame, which CiaClient raises as RpcMError naming where it faulted.
class RpmsRpc::ChartReadsIrisErrorsTest < Minitest::Test
  SLUG = "iris-chart-read-errors"
  CHART_READS = [
    "ORWPT ID INFO", "BEHOPTCX PTINFO", "BEHOPTPC GETBDP", "ORWPT CWAD",
    "ORQQPL LIST", "ORQQAL LIST", "ORWPS ACTIVE", "ORQQVI VITALS"
  ].freeze
  # IRIS names an M error <NAME>LABEL+offset^ROUTINE.
  IRIS_M_ERROR = /<[A-Z]+>[A-Z0-9%]*(\+\d+)?\^[A-Z0-9%]+/

  def captures = CapturedReplies.file(SLUG).fetch("captures")

  def replay(capture)
    client = CapturedReplies::ReplayCiaClient.new(capture.fetch("rpc") => [ capture.fetch("raw_return") ])
    client.call_rpc(capture.fetch("rpc"), *capture.fetch("inputs"))
  end

  def test_every_chart_read_has_a_missing_patient_and_an_m_error_capture_from_iris
    assert_equal "bcer-9.0-20261107-312e774-iris", CapturedReplies.file(SLUG).fetch("release_tag")
    CHART_READS.each do |rpc|
      names = captures.select { |c| c["rpc"] == rpc }.map { |c| c["name"] }
      assert(names.any? { |n| n.end_with?("_missing_patient") }, "#{rpc} has no missing-patient capture")
      assert(names.any? { |n| n.end_with?("_m_error") }, "#{rpc} has no M error capture")
    end
  end

  def test_a_missing_patient_is_answered_as_data
    captures.select { |c| c["name"].end_with?("_missing_patient") }.each do |capture|
      replay(capture)
    rescue RpmsRpc::Client::RpcError => e
      flunk "#{capture['name']}: a missing patient raised #{e.class}: #{e.message}"
    end
  end

  def test_an_m_error_raises_naming_where_it_faulted
    captures.select { |c| c["name"].end_with?("_m_error") }.each do |capture|
      error = assert_raises(RpmsRpc::Client::RpcMError, capture["name"]) { replay(capture) }
      assert_match IRIS_M_ERROR, error.message, "#{capture['name']}: no IRIS <NAME>LABEL+off^ROUTINE"
    end
  end
end
