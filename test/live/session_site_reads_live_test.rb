# frozen_string_literal: true

require_relative "live_helper"
require_relative "wire_reads"
require "rpms_rpc/api/orwu"
require "rpms_rpc/api/encounter"
require "rpms_rpc/api/e_signature"
require "rpms_rpc/api/order"

# The date, name and site reads VueCentric makes around a chart and an order,
# as the provider (rpms-rpc#957), each checked against another source of the
# same answer:
#
# - Orwu.dialog_datetime (ORWD DT) and Orwu.valid_datetime (ORWU VALDT): the
#   date expressions the client sends, against ORWU DT (Orwu.fileman_datetime)
#   for the same expression; a string ^%DT rejects is nil.
# - Orwu.external_name (ORWU EXTNAME): an entry's .01, against FileMan.
# - Encounter.anytime_encounters? (ORWPCE ANYTIME): the ORWPCE ANYTIME
#   ENCOUNTERS parameter, against ORWU PARAM.
# - ESignature.pki_user? and pki_site? (ORWOR PKIUSE, ORWOR PKISITE): the
#   provider has no certificate thumbprint (#200 9999999.2), and the site's
#   #100.7 entry says whether PKI is on.
# - Order.pfss_active? (ORWPFSS IS PFSS ACTIVE?): PFSS is off on the build.
#
# Reads only.
class SessionSiteReadsLiveTest < LiveSpec::Test
  include WireReads

  runs_as :provider

  PROFILE_MD = 206 # the provider's account on every build
  OTHER_USER = 2 # USER,TEST, a user the build seeds
  SEED_CHANGED = "the seed may have changed: is this the demo image?"

  def test_date_expressions_agree_with_orwu_dt
    [ "T", "T-7", "T+1@08:00", "N" ].each do |expression|
      expected = RpmsRpc::Orwu.fileman_datetime(expression)
      refute_nil expected, "ORWU DT read #{expression}"
      dialog = RpmsRpc::Orwu.dialog_datetime(expression)
      if expression == "N"
        assert_match(/\A#{expected.split('.').first}\.\d{1,6}\z/, dialog, "N is today with a time")
      else
        assert_equal expected, dialog, "ORWD DT for #{expression}"
        assert_equal expected.split(".").first, RpmsRpc::Orwu.valid_datetime(expression.split("@").first), "ORWU VALDT for #{expression}"
      end
    end
    assert_nil RpmsRpc::Orwu.dialog_datetime("FOO")
    assert_nil RpmsRpc::Orwu.valid_datetime("FOO")
    assert_match(/\A\d{7}\.\d{1,6}\z/, RpmsRpc::Orwu.valid_datetime("N", flags: "TS"), "%DT TS keeps the time")
  end

  def test_an_entrys_external_name_is_its_01
    [ [ PROFILE_MD, "200" ], [ OTHER_USER, "200" ] ].each do |ien, file|
      name = entry(file, ien, ".01").dig(".01", :external)
      assert_equal name, RpmsRpc::Orwu.external_name(ien, file), "file #{file} entry #{ien}"
    end
    assert_nil RpmsRpc::Orwu.external_name(999_999, "200")
    assert_nil RpmsRpc::Orwu.external_name(1, "999999"), "a file with no global root"
  end

  def test_the_settings_follow_their_parameters
    anytime = parameter("ORWPCE ANYTIME ENCOUNTERS")
    assert_equal anytime.to_i.positive?, RpmsRpc::Encounter.anytime_encounters?, "ORWPCE ANYTIME ENCOUNTERS is #{anytime.inspect}"
    assert_empty entry("200", PROFILE_MD, "9999999.2").dig("9999999.2", :internal).to_s, "the provider has a PKI thumbprint; #{SEED_CHANGED}"
    refute RpmsRpc::ESignature.pki_user?, "no thumbprint, no PKI signature"
    refute RpmsRpc::ESignature.pki_user?(PROFILE_MD)
    site_on = listed("100.7", ".01;.02").any? { |e| e[:pieces][1] == "1" }
    assert_equal site_on, RpmsRpc::ESignature.pki_site?, "#100.7 says PKI is #{site_on ? 'on' : 'off'} at the site"
    refute RpmsRpc::Order.pfss_active?, "PFSS is off on the demo build; #{SEED_CHANGED}"
  end

  private

  # A parameter's value for the signed-on user, as ORWU PARAM reads it.
  def parameter(name) = client.with_context(CPRS_CHART) { rows("ORWU PARAM", name).first.to_s }
end
