# frozen_string_literal: true

require_relative "live_helper"
require "rpms_rpc/api/agg"
require "rpms_rpc/api/ddr_fileman"

# Agg.update_legal_names adds a legal name (rpms-rpc#627): proc "A" with a
# blank RIEN files a new PATIENT NAME CHANGES (#9000033) row of the patient's
# own, on the caller's date, with its proof, and AG's edit of that row files
# ENTERED BY. A repeat of the add is refused and adds no row. Legal-name
# edits are registration work (owner decision, 2026-11-18): this runs as the
# front desk clerk, and the provider is refused (below). Every add writes, so
# run on a disposable container. Each test draws its own day, so a rerun on
# the same container finds no row of its own already there.
module AggLegalNameAddLive
  PATIENT_A = 990_031 # EMBER,AVERY, a synthetic seed patient
  PATIENT_B = 990_032 # FLINT,REESE
  MARRIAGE_CERTIFICATE = "25" # #9000030, TYPE "NL": passes the .04 screen
  SOCIAL_SECURITY_CARD = "29" # #9000030, TYPE "L": refused by it

  def add(dfn, day, name, proof: MARRIAGE_CERTIFICATE, **extra)
    RpmsRpc::Agg.update_legal_names(dfn: dfn, proc: "A", rien: "",
                                    params: { "AGGLNDTC" => day.strftime("%m/%d/%Y"), "AGGLNMC" => name,
                                              "AGGLNPRF" => proof }.merge(extra))
  end

  # A day of its own for each test, from the run's one random stream.
  def a_day = Date.new(2001, 1, 1) + rand(9000)

  def fileman(day) = format("%<y>d%<m>02d%<d>02d", y: day.year - 1700, m: day.month, d: day.day)

  # The row's internal fields, read back through FileMan.
  def row(ien)
    reply = RpmsRpc::DdrFileman.gets_entry(file: "9000033", iens: "#{ien},", fields: ".01;.02;.03;.04;.05;.06", flags: "I")
    refute_nil reply, "DDR GETS ENTRY DATA gave no reply"
    refute reply[:error], "no #9000033 row #{ien}"
    reply[:fields].transform_values { |value| value[:internal] }
  end

  # Every #9000033 row of the patient, by IEN: [.01, .02, .03].
  def rows_of(dfn)
    listed = RpmsRpc::DdrFileman.lister(file: "9000033", fields: "@;.01;.02;.03", flags: "IP", xref: "C", part: dfn.to_s)
    refute_nil listed, "DDR LISTER gave no reply"
    assert listed[:data] && !listed[:error] && listed[:more].nil?, "DDR LISTER did not list #9000033: #{listed.inspect}"
    listed[:entries].select { |entry| entry[:pieces][1] == dfn.to_s }.to_h { |entry| [ entry[:ien], entry[:pieces] ] }
  end
end

class AggLegalNameAddLiveTest < LiveSpec::Test
  include AggLegalNameAddLive

  runs_as :front_desk_clerk
  writes!

  def test_an_add_files_a_new_row_with_the_proof_and_ag_files_entered_by
    day = a_day
    result = add(PATIENT_A, day, "LIVE,LEGALONE", "AGGLGDOC" => "LIVE-0615")

    assert result[:success], result.inspect
    assert_equal({ ".01" => fileman(day), ".02" => PATIENT_A.to_s, ".03" => "LIVE,LEGALONE", ".04" => MARRIAGE_CERTIFICATE,
                   ".05" => "LIVE-0615", ".06" => client.duz.to_s },
                 row(result[:ien]))
  end

  def test_another_patients_add_on_the_same_day_is_a_new_row_and_leaves_the_first_unchanged
    day = a_day
    first = add(PATIENT_A, day, "LIVE,LEGALA")
    assert first[:success], first.inspect
    before = row(first[:ien])

    second = add(PATIENT_B, day, "LIVE,LEGALB")

    assert second[:success], second.inspect
    refute_equal first[:ien], second[:ien], "the second patient's add is a row of its own"
    assert_equal [ PATIENT_B.to_s, "LIVE,LEGALB" ], row(second[:ien]).values_at(".02", ".03")
    assert_equal before, row(first[:ien]), "the first patient's row is unchanged"
  end

  def test_a_repeat_of_the_add_is_refused_and_adds_no_row
    day = a_day
    first = add(PATIENT_A, day, "LIVE,LEGALREPEAT")
    assert first[:success], first.inspect
    before = rows_of(PATIENT_A)

    again = add(PATIENT_A, day, "LIVE,LEGALREPEAT")

    assert_equal [ false, :legal_name_exists, first[:ien] ], again.values_at(:success, :error, :ien), again.inspect
    assert_equal before, rows_of(PATIENT_A)
  end

  def test_a_proof_the_field_does_not_take_is_refused_and_files_nothing
    before = rows_of(PATIENT_A)

    result = add(PATIENT_A, a_day, "LIVE,LEGALPROOF", proof: SOCIAL_SECURITY_CARD)

    assert_equal [ false, :proof_unverified ], result.values_at(:success, :error), result.inspect
    assert_equal before, rows_of(PATIENT_A)
  end

  def test_an_unknown_patient_is_refused_with_nothing_written
    unknown = 999_999_999

    result = add(unknown, a_day, "LIVE,LEGALNOONE")

    assert_equal [ false, :invalid_dfn ], result.values_at(:success, :error), result.inspect
    assert_empty rows_of(unknown)
  end
end

# The provider holds no AGGRPC (README, Test roles), so the add's lock is
# refused before anything is read or filed.
class AggLegalNameAddProviderLiveTest < LiveSpec::Test
  include AggLegalNameAddLive

  runs_as :provider
  writes!

  def test_the_provider_is_refused_and_nothing_is_filed
    before = rows_of(PATIENT_A)

    error = assert_raises(RpmsRpc::Client::RpcRefusedError) { add(PATIENT_A, a_day, "LIVE,LEGALPROVIDER") }

    assert_match(/AGGRPC|Access denied/, error.message)
    assert_equal before, rows_of(PATIENT_A)
  end
end
