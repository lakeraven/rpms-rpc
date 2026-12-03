# frozen_string_literal: true

require_relative "live_helper"
require "rpms_rpc/api/ddr_fileman"

# What the two AG registration protocols run on the build (rpms-rpc#419).
#
# After an AGG add or update, AG^AGHL7 fires protocol AG REGISTER A PATIENT or
# AG UPDATE A PATIENT through EN^XQOR (AGHL7.m:41-42). Both are extended
# actions (TYPE X), so what a firing runs is each one's ITEM multiple
# (#101.01, field 10), each item through EN^XQOR again (XQOR1.m:17-18); an
# event driver's subscribers are its SUBSCRIBERS multiple (#101.0775, field
# 775), read here too. The MPI package names the subscribers that would send
# the MPI message from these events: AGMP MPI REGISTRATION and AGMP MPI
# UPGRADE (REG^AGMPADT and UPDATE^AGMPADT, AGMPADT.m:94-97, :112-115). If
# either hung under these protocols, a registration through AGG would reach
# the MPI without ^AGMPIHLO, and :mpi_message would be wrong.
#
# The answer, read as the front desk clerk through DDR LISTER and DDR GETS
# ENTRY DATA (CIAV VUECENTRIC) on bcer-9.0-20261202-50654f9-ydb:
#
# - Neither protocol has an item or a subscriber, and neither has an entry or
#   exit action. Firing either one runs nothing: no MPI message, and no HL7
#   message to anyone.
# - The FOIA PROTOCOL global ships one item under each, the Dental EDR
#   (Dentrix) interface: BADE PATIENT A28 under REGISTER and BADE PATIENT A31
#   under UPDATE. openrpms detaches both until a site configures that link
#   (openrpms reconciliation/shared/DETBADE.m and docs/DEVIATIONS.md,
#   openrpms#588). The two BADE protocols stay defined, for a site to attach
#   again.
# - AGMP MPI REGISTRATION and AGMP MPI UPGRADE are not defined on the build.
#   The only AGMP MPI protocols are ADMIT DISCHARGE and CHECKIN CHECKOUT,
#   which subscribe to movement and appointment events, not registration
#   (AGMPADT.m:36-37, :63-64).
#
# So :mpi_message holds: nothing on the build sends the MPI message for an
# AGG registration. The spec reads only.
class RegistrationProtocolSubscribersLiveTest < LiveSpec::Test
  runs_as :front_desk_clerk

  PROTOCOL_FILE = "101"
  ITEM_SUBFILE = "101.01"
  SUBSCRIBERS_SUBFILE = "101.0775"
  REGISTRATION_PROTOCOLS = [ "AG REGISTER A PATIENT", "AG UPDATE A PATIENT" ].freeze

  def test_neither_registration_protocol_runs_an_item_or_a_subscriber
    REGISTRATION_PROTOCOLS.each do |name|
      ien = protocol_ien(name)

      assert_equal({ ".01" => name, "2" => "", "4" => "X", "15" => "", "20" => "" }, protocol_fields(ien),
                   "#{name}: an enabled extended action with no entry or exit action of its own")
      assert_empty listed(ITEM_SUBFILE, ien), "#{name} runs no item"
      assert_empty listed(SUBSCRIBERS_SUBFILE, ien), "#{name} has no subscriber"
    end
  end

  # The same subfile read lists the items of a protocol that has them, so the
  # empty lists above are the build's answer, not a read that came back empty.
  def test_the_item_read_lists_the_items_of_a_protocol_that_has_them
    refute_empty listed(ITEM_SUBFILE, protocol_ien("DGPM MOVEMENT EVENTS"))
  end

  def test_the_dental_interface_items_are_detached_and_still_defined
    { "AG REGISTER A PATIENT" => "BADE PATIENT A28", "AG UPDATE A PATIENT" => "BADE PATIENT A31" }.each do |parent, item|
      item_ien = protocol_ien(item)

      refute_includes listed(ITEM_SUBFILE, protocol_ien(parent)).map { |row| row[:pieces].first }, item_ien,
                      "#{item} is not an item of #{parent} (openrpms DETBADE)"
    end
  end

  def test_the_mpi_subscribers_for_registration_are_not_defined_on_the_build
    names = RpmsRpc::DdrFileman.list_all(file: PROTOCOL_FILE, fields: ".01", part: "AGMP MPI").map { |row| row[:pieces].first }

    assert_equal [ "AGMP MPI ADMIT DISCHARGE", "AGMP MPI CHECKIN CHECKOUT" ], names
  end

  private

  # The IEN of the one protocol with exactly this name (the B index matches
  # by prefix).
  def protocol_ien(name)
    rows = RpmsRpc::DdrFileman.list_all(file: PROTOCOL_FILE, fields: ".01", part: name)
    exact = rows.select { |row| row[:pieces].first == name }
    assert_equal 1, exact.size, "one PROTOCOL entry named #{name}: is this the pinned build?"
    exact.first[:ien]
  end

  # NAME, DISABLE, TYPE, EXIT ACTION and ENTRY ACTION, internal.
  def protocol_fields(ien)
    reply = RpmsRpc::DdrFileman.gets_entry(file: PROTOCOL_FILE, iens: "#{ien},", fields: ".01;2;4;15;20", flags: "I")
    refute_nil reply, "DDR GETS ENTRY DATA gave no reply for PROTOCOL #{ien}"
    refute reply[:error], "DDR GETS ENTRY DATA could not read PROTOCOL #{ien}"
    %w[.01 2 4 15 20].to_h { |field| [ field, reply[:fields].dig(field, :internal).to_s ] }
  end

  # Every entry of a protocol's ITEM or SUBSCRIBERS multiple, in IEN order.
  def listed(subfile, ien) = RpmsRpc::DdrFileman.list_all(file: subfile, iens: ",#{ien},", fields: ".01", xref: "#")
end
