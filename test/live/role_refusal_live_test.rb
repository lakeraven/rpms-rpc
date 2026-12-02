# frozen_string_literal: true

require_relative "live_helper"
require "rpms_rpc/api/agg"
require "rpms_rpc/api/scheduling"
require "rpms_rpc/api/referral"
require "rpms_rpc/api/behavioral_health/reference"
require "rpms_rpc/api/practitioner"
require "rpms_rpc/api/coverage"
require "rpms_rpc/api/audit"
require "rpms_rpc/api/patient"
require "rpms_rpc/api/bcma"

# Least privilege, proven by refusal (#452). Every other live spec runs as the
# test role whose work it proves; this one runs as every role a broker signs
# on and proves each role's row is minimal: the role is answered under each
# option its row holds and refused under the rest. Each option is tried with
# one read that files nothing.
#
# What a role holds is its row in RpmsRpc::TestRoles (contexts and
# XUPROGMODE), the build's seed (SEEDPERS): most rows as observed on
# bcer-9.0-20261124-60d39b6-ydb, and the bh_provider and care_manager rows
# as openrpms main seeds them (OR CPRS GUI CHART for bh_provider,
# openrpms#1343; the care_manager account, openrpms#1401), which no published
# release carries yet, and the provider's LKR FIELD AUDIT as openrpms main
# seeds it (openrpms#1264), and the nurse's PSB GUI CONTEXT - USER
# (openrpms#1230, first carried by bcer-9.0-20261202-a95ad8c-ydb). The
# operator holds XUPROGMODE, so the broker lets it run any RPC
# (CANRUN^CIANBACT, CIANBACT.m:141). When a release
# changes a role's menus this spec fails, and the row moves with the build.
class RoleRefusalLiveTest < LiveSpec::Test
  runs_as :provider, :nurse, :medical_assistant, :front_desk_clerk, :registration_supervisor, :scheduler, :bh_provider, :care_manager, :operator

  # One read per option: registration's own field check, scheduling's clinic
  # list, a patient's referrals, Behavioral Health's clinic list, and a user's
  # divisions and classes (TIU DIV AND CLASS INFO, in OR CPRS GUI CHART only),
  # iCare's insurance read (BQI PATIENT INSURANCE, in BQIRPC only), an ER
  # visit's FileMan audit trail (LKR FIELD AUDIT, in its own option only), and
  # BCMA's cover sheet (PSB COVERSHEET1, in PSB GUI CONTEXT - USER only).
  # A release older than a row's grant fails here, naming the option.
  PROFILE_MD = 206 # the provider's account, a user every build seeds
  DEMO_TWO = 99_902 # DEMO,PATIENT TWO, a demo patient with Medicaid coverage
  ER_VISIT = 9_009_080

  READS = {
    "AGGRPC" => -> { RpmsRpc::Agg.validate_field(params: { "AGGPTDOB" => "01/01/1950", "DFN" => "" }) },
    "BSDXRPC" => -> { RpmsRpc::Scheduling.hospital_locations },
    "BMCRPC" => -> { RpmsRpc::Referral.for_patient(DEMO_TWO) },
    "AMHGRPC" => -> { RpmsRpc::BehavioralHealth::Reference.clinics },
    "OR CPRS GUI CHART" => -> { RpmsRpc::Practitioner.roles(PROFILE_MD) },
    "BQIRPC" => -> { RpmsRpc::Coverage.for_patient(DEMO_TWO) },
    "LKR FIELD AUDIT" => -> { RpmsRpc::Audit.field_audit(file: ER_VISIT, ien: 1) },
    "PSB GUI CONTEXT - USER" => -> { RpmsRpc::Bcma.med_administrations(dfn: DEMO_TWO) }
  }.freeze

  READS.each do |option, read|
    define_method("test_#{option.downcase.tr(" ", "_")}_answers_its_holders_and_refuses_everyone_else") do
      if role_row.holds?(option)
        refute_nil read.call, "#{role}'s row holds #{option}, and its read gave no answer"
      else
        error = assert_raises(RpmsRpc::Client::RpcRefusedError, "#{role}'s row does not hold #{option}, and its read was answered") do
          read.call
        end
        assert_match(/Access denied for remote procedure/, error.message)
      end
    end
  end

  # Opening a patient (Patient.open) runs RPMS's sensitive-record check under
  # OR CPRS GUI CHART, so it opens for the roles whose row holds that option
  # and is refused for the rest. DEMO,PATIENT TWO is not a sensitive record,
  # so the check files nothing.
  def test_opening_a_patient_answers_holders_of_or_cprs_gui_chart_and_refuses_everyone_else
    if role_row.holds?(RpmsRpc::DgSensitive::CONTEXT)
      assert_predicate RpmsRpc::Patient.open(DEMO_TWO), :open?, "#{role}'s row holds OR CPRS GUI CHART"
    else
      error = assert_raises(RpmsRpc::Client::RpcRefusedError, "#{role}'s row does not hold OR CPRS GUI CHART, and the open was answered") do
        RpmsRpc::Patient.open(DEMO_TWO)
      end
      assert_match(/Access denied for remote procedure/, error.message)
    end
  end

  # The BMX broker checks BMXRPC on the first RPC after the codes
  # (ADDCTXT^BMXMSEC); a CIA registration runs its duplicate lookup there.
  def test_the_bmx_broker_signs_on_its_holders_and_refuses_everyone_else
    port = ENV["BMX_PORT"].to_s.strip
    flunk "BMX_PORT is not set: this spec signs on to the target's BMX broker too" if port.empty?

    bmx = RpmsRpc::BmxClient.new(host: ENV.fetch("BROKER_HOST"), port: Integer(port), timeout: 30)
    bmx.connect
    if role_row.holds?("BMXRPC")
      assert bmx.authenticate(*sign_on_pair)[:success], "#{role}'s row holds BMXRPC"
    else
      assert_raises(RpmsRpc::Client::ContextRefusedError, "#{role}'s row does not hold BMXRPC, and BMX signed it on") do
        bmx.authenticate(*sign_on_pair)
      end
    end
  ensure
    bmx&.disconnect
  end
end
