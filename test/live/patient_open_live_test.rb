# frozen_string_literal: true

require_relative "live_helper"
require "rpms_rpc/api/patient"
require "rpms_rpc/api/patient_selection"
require "rpms_rpc/api/ddr_fileman"
require "rpms_rpc/server_clock"

# Patient.open as the provider, who holds no DG SENSITIVITY key: RPMS's
# sensitive-record check, and its access log once the user chooses to go on,
# the way VueCentric opens a patient. The patients are found as the provider
# finds them (PatientSelection.find): TANGO,MARLOWE is the demo build's
# sensitive record, DEMO,PATIENT TWO is not. The access log is read back from
# DG SECURITY LOG (#38.1), whose ACCESS multiple (#38.11) holds one entry per
# logged access: .01 the date/time, 2 the user. Acknowledging files one entry
# and a bulletin, so this spec writes.
class PatientOpenLiveTest < LiveSpec::Test
  runs_as :provider
  proves "S-CHT-01.4"
  writes!

  SENSITIVE = "TANGO,MARLOWE"
  PLAIN = "DEMO,PATIENT TWO"

  def test_a_patient_whose_record_is_not_sensitive_opens
    opening = RpmsRpc::Patient.open(dfn_of(PLAIN, sensitive: false))

    assert_predicate opening, :open?
    assert_equal [ 0, [] ], [ opening.code, opening.messages ]
  end

  def test_a_sensitive_record_warns_and_logs_one_access_once_acknowledged
    dfn = dfn_of(SENSITIVE, sensitive: true)
    before = access_entries(dfn)

    warned = RpmsRpc::Patient.open(dfn)
    assert_predicate warned, :needs_acknowledgment?
    assert_equal 2, warned.code, "PTSEC's code for a sensitive record and a user without DG SENSITIVITY"
    assert_equal [ "***WARNING***", "***RESTRICTED RECORD***" ], warned.messages.first(2)
    assert_equal before, access_entries(dfn), "the warning alone logs nothing"

    opened = RpmsRpc::Patient.open(dfn, acknowledge: true)
    assert_predicate opened, :open?

    added = access_entries(dfn) - before
    assert_equal 1, added.size, "acknowledging files exactly one DG SECURITY LOG access entry: #{added.inspect}"
    logged_at, user = added.first[:pieces]
    assert_equal client.duz.to_s, user, "the entry names the signed-on provider"
    assert_equal RpmsRpc::ServerClock.today, RpmsRpc::FilemanDateParser.parse_datetime(logged_at).to_date,
                 "the entry is dated the server's today"
  end

  private

  # The patient's DFN, found by name as the provider's search lists it, and
  # whether that search flags the record sensitive.
  def dfn_of(name, sensitive:)
    row = RpmsRpc::PatientSelection.find(name).find { |r| r[:name] == name }
    flunk "the provider's search for #{name} does not list it on this build" unless row
    assert_equal sensitive, row[:sensitive], "#{name} is #{'not ' unless sensitive}a sensitive record on the demo build"
    row[:dfn]
  end

  # The patient's DG SECURITY LOG access entries, [{ ien:, pieces: [.01, 2] }].
  def access_entries(dfn)
    RpmsRpc::DdrFileman.list_all(file: "38.11", iens: ",#{dfn},", fields: ".01;2", xref: "#")
  end
end
