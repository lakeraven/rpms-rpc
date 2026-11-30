# frozen_string_literal: true

require_relative "live_helper"
require_relative "wire_reads"
require "rpms_rpc/api/refill_request"
require "rpms_rpc/api/ddr_fileman"
require "rpms_rpc/fileman_date_parser"

# The e-prescribing refill queue, as the provider who works it (rpms-rpc#959):
# RefillRequest.queue (APSPESG GETLIST), status (APSPES2 RREQSTAT), mapping
# (APSPESG GETREC), detail (APSPESG1 DETAIL) and queue_count (APSPESG
# QUEVWCNT), each checked against the request's APSP REFILL REQUESTS
# (#9009033.91) entry read through DDR GETS ENTRY DATA and DDR LISTER.
#
# The demo image has no e-prescribing data and no RPC that receives a
# pharmacy's request, so each test files one through DDR FILER, as the
# provider: a synthetic pharmacy (#9009033.9) and a synthetic renewal request
# for a demo patient, status 5 (TO BE MAPPED). Its HL7 MESSAGE (5) is word
# processing, which DDR FILER cannot file. Teardown deletes both, and a
# deleted request reads as not on file.
class RefillRequestLiveTest < LiveSpec::Test
  include WireReads

  runs_as :provider
  writes!

  REFILL = RpmsRpc::RefillRequest
  REQUESTS = "9009033.91"
  PHARMACIES = "9009033.9"
  DFN = 990_001       # a demo patient
  OTHER_DFN = 990_002 # a demo patient with no request
  ASPIRIN = 1521      # the demo image's outpatient orderable item (#101.43)
  CLINIC = 10         # DEMO PRIMARY CARE (#44)
  SIG = "TAKE ONE TABLET BY MOUTH EVERY DAY"
  REQUEST_FIELDS = ".01;.03;.04;.12;1.1;1.2;1.3;1.4;1.5;1.6;1.7"

  def setup
    super
    @pharmacy = file_rows(PHARMACIES, [
      [ ".01", "DEMO PHARMACY" ], [ ".02", "0000001" ], [ ".1", "DEMO PHARMACY" ], [ "1.1", "1 DEMO WAY" ],
      [ "1.3", "ANYWHERE" ], [ "1.4", "MT" ], [ "1.5", "59000" ], [ "2.1", "4065550100" ], [ "2.2", "4065550101" ],
      [ "6.1", "N" ]
    ])
    @message_id = "DEMO#{rand(100_000..999_999)}"
    @ien = file_rows(REQUESTS, [
      [ ".01", @message_id ], [ ".03", "5" ], [ ".04", value("ORWU DT", "NOW") ], [ ".11", "DMP" ], [ ".12", "R" ],
      [ "1.1", ASPIRIN.to_s ], [ "1.12", "0" ], [ "1.2", DFN.to_s ], [ "1.3", client.duz.to_s ], [ "1.4", "30" ],
      [ "1.5", "30" ], [ "1.6", CLINIC.to_s ], [ "1.7", @pharmacy ], [ "1.9", "2" ]
    ], subentries: [ [ "9009033.912", "30 TABLET" ], [ "9009033.913", SIG ] ])
  end

  def teardown
    if client
      remove(REQUESTS, @ien)
      remove(PHARMACIES, @pharmacy)
      if @ien
        assert_nil REFILL.status(@ien), "request #{@ien} still reads a status after its delete"
        assert_nil REFILL.mapping(@ien)
        assert_nil REFILL.detail(@ien)
        refute_includes REFILL.queue.map { |r| r[:ien] }, @ien.to_i, "the deleted request is still queued"
      end
    end
    super
  end

  def test_the_queue_lists_the_request_as_filed
    filed = entry(REQUESTS, @ien, REQUEST_FIELDS)
    row = REFILL.queue.find { |r| r[:ien] == @ien.to_i }
    refute_nil row, "request #{@ien} is not in the unprocessed queue"

    assert_equal filed.dig(".01", :external), row[:message_id]
    assert_equal({ code: filed.dig(".03", :internal).to_i, name: filed.dig(".03", :external) }, row[:status])
    assert_equal :renewal, row[:request_type], ".12 is #{filed.dig('.12', :external)}"
    assert_equal RpmsRpc::FilemanDateParser.parse_datetime_or_date(filed.dig(".04", :internal)), row[:received_at]
    assert_equal({ dfn: DFN, name: filed.dig("1.2", :external) }, row[:patient])
    assert_equal filed.dig("1.2", :external), row[:patient_name]
    assert_equal({ duz: client.duz.to_i, name: filed.dig("1.3", :external) }, row[:provider])
    assert_equal({ ien: CLINIC, name: filed.dig("1.6", :external) }, row[:location])
    assert_equal [ @pharmacy.to_i, filed.dig("1.7", :external) ], row[:pharmacy].values_at(:ien, :name)
    assert_equal ASPIRIN, row[:medication][:orderable_item_ien]
    assert_equal SIG, row[:sig]
    assert_match(/\AD:30 QTY:30 RF:2 /, row[:order_summary])
    assert_includes row[:match_notes], "Failed to map Order Number", ".11 ITEMS MATCHED is DMP: no order"
    assert_nil row[:denied]
    puts "\n#{role}: request #{@ien} queued as #{row.slice(:message_id, :status, :request_type, :received_at).inspect}"
  end

  def test_the_queue_filters_by_status_type_and_message_date
    today = RpmsRpc::FilemanDateParser.parse_date(fm_today.to_s)
    listed = ->(**opts) { REFILL.queue(**opts).map { |r| r[:ien] } }

    assert_includes listed.call(statuses: [ 5 ]), @ien.to_i
    refute_includes listed.call(statuses: [ 3 ]), @ien.to_i, "a TO BE MAPPED request is not denied"
    refute_includes listed.call(types: [ :change ]), @ien.to_i, "a renewal request is not a change request"
    assert_includes listed.call(types: %i[renewal change], from: today - 1, to: today), @ien.to_i
    refute_includes listed.call(from: today - 10, to: today - 1), @ien.to_i, "it arrived today, not before"
  end

  def test_the_status_reads_03
    filed = entry(REQUESTS, @ien, ".03")
    assert_equal({ code: filed.dig(".03", :internal).to_i, name: filed.dig(".03", :external) }, REFILL.status(@ien))
    assert_nil REFILL.status(999_999_999), "no such request"
  end

  def test_the_mapping_reads_the_file_entry
    filed = entry(REQUESTS, @ien, REQUEST_FIELDS)
    mapping = REFILL.mapping(@ien)

    assert_equal({ ien: ASPIRIN, name: filed.dig("1.1", :external) }, mapping[:orderable_item])
    assert_equal filed.dig("1.4", :internal).to_i, mapping[:quantity]
    assert_equal filed.dig("1.5", :internal).to_i, mapping[:days_supply]
    assert_equal subentries("9009033.912"), mapping[:instructions]
    assert_equal subentries("9009033.913"), mapping[:sig]
    assert_nil REFILL.mapping(999_999_999), "no such request"
  end

  def test_the_detail_shows_the_mapped_request
    filed = entry(REQUESTS, @ien, REQUEST_FIELDS)
    lines = REFILL.detail(@ien).split("\n", -1)
    mapped = lines.drop_while { |l| l != "   MAPPED DATA:" }

    refute_empty mapped, "DETAIL has no MAPPED DATA section: #{lines.first(3).inspect}"
    assert_includes mapped, "       Patient: #{filed.dig('1.2', :external)}"
    assert(mapped.any? { |l| l.start_with?("      Provider: #{filed.dig('1.3', :external)} Ph:") }, "the mapped provider")
    assert(mapped.any? { |l| l.start_with?("    Medication: #{filed.dig('1.1', :external)}") }, "the mapped medication")
    assert_includes mapped, "           SIG: #{SIG}"
    assert(mapped.any? { |l| l.start_with?("      Pharmacy: #{filed.dig('1.7', :external)} Ph:") }, "the mapped pharmacy")
    assert_nil REFILL.detail(999_999_999), "no such request"
  end

  def test_the_count_is_the_requests_waiting_to_be_mapped
    waiting = listed(REQUESTS, "@;.03;1.2").select { |e| %w[4 5].include?(e[:pieces][0]) }
    refute(waiting.any? { |e| e[:pieces][1] == OTHER_DFN.to_s }, "DFN #{OTHER_DFN} has a request; is this the demo image?")

    assert_equal({ count: waiting.size, patient_has_request: true }, REFILL.queue_count(DFN))
    assert_equal({ count: waiting.size, patient_has_request: false }, REFILL.queue_count(OTHER_DFN))
  end

  # A failed call raises, never an empty queue: a session whose connection is
  # gone raises Client::ConnectionError from every read.
  def test_a_failed_call_raises_not_an_empty_queue
    gone = RpmsRpc::CiaClient.new(host: ENV.fetch("BROKER_HOST"), port: Integer(ENV.fetch("BROKER_PORT")), timeout: 30)
    gone.connect
    gone.authenticate(*sign_on_pair)
    gone.disconnect
    RpmsRpc.with_client(gone) do
      assert_raises(RpmsRpc::Client::ConnectionError) { REFILL.queue }
      assert_raises(RpmsRpc::Client::ConnectionError) { REFILL.status(@ien) }
      assert_raises(RpmsRpc::Client::ConnectionError) { REFILL.mapping(@ien) }
      assert_raises(RpmsRpc::Client::ConnectionError) { REFILL.detail(@ien) }
      assert_raises(RpmsRpc::Client::ConnectionError) { REFILL.queue_count(DFN) }
    end
  end

  private

  # Files one entry of +file+ (and one entry of each subfile) with DDR FILER
  # ADD; its IEN.
  def file_rows(file, fields, subentries: [])
    rows = fields.map { |field, val| { file: file, field: field, iens: "+1,", value: val } }
    subentries.each_with_index { |(sub, text), i| rows << { file: sub, field: ".01", iens: "+#{i + 2},+1,", value: text } }
    filed = RpmsRpc::DdrFileman.filer(mode: "ADD", rows: rows)
    assert filed && filed[:success], "DDR FILER could not file a #{file} entry: #{filed.inspect}"
    filed[:iens].fetch(1)
  end

  def remove(file, ien)
    return unless ien

    deleted = RpmsRpc::DdrFileman.filer(mode: "EDIT", rows: [ { file: file, field: ".01", iens: "#{ien},", value: "@" } ])
    assert deleted && deleted[:success], "DDR FILER could not delete #{file} entry #{ien}: #{deleted.inspect}"
  end

  # The .01 of each entry of a subfile of the request, in order.
  def subentries(subfile) = listed(subfile, "@;.01", iens: ",#{@ien},").map { |e| e[:pieces][0] }
end
