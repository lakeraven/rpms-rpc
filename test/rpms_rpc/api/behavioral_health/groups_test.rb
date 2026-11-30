# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/behavioral_health/groups"
require_relative "../../captured_replies"

# RpmsRpc::BehavioralHealth::Groups on the AMHG replies a fresh rpms-ydb
# container sent (test/fixtures/captured_replies/amhg-groups-cases.yml),
# replayed through CiaClient's GLOBAL ARRAY read, per ADR 0009: the parameter
# each read sends, and the empty and not-on-file answers. A fresh container
# has no BH group; a filled group is pinned in patient_records_test.rb
# (rpms-rpc#622, #919). These replies are why Wire#rows and #text_lines split
# the frame (#673).
class BehavioralHealthGroupsTest < Minitest::Test
  G = RpmsRpc::BehavioralHealth::Groups
  SLUG = "amhg-groups-cases"
  NOT_ON_FILE = "999999"

  def teardown
    RpmsRpc.reset!
  end

  def capture(name) = CapturedReplies.file(SLUG).fetch("captures").find { |c| c["name"] == name }

  def replay(name)
    client = CapturedReplies::ReplayCiaClient.new((capture(name)["rpc"] || "AMHG GET GROUPS") => [ CapturedReplies.raw(SLUG, name) ])
    RpmsRpc.configure { |cfg| cfg.client = client }
    client
  end

  def sent(client) = client.calls.reject { |c| c[:rpc] == :create_context }.map { |c| c[:params] }

  def test_groups_with_none_on_file_is_empty_and_sends_from_to_provider
    client = replay("groups_none")

    assert_empty G.groups("4", from: "3000101", to: "3271231"), "the typed header is not a group"
    assert_equal [ capture("groups_none")["inputs"] ], sent(client)
  end

  # Each read of one group answers only a group the patient is on
  # (rpms-rpc#919): it reads the group's patients first, and a group not on
  # file has none, so each answers nil with only that read sent. The group
  # reads on a group of hers are in patient_records_test.rb.
  %w[group_information group_patients group_cpt group_edu group_pov group_soap group_secondary_providers].each do |reader|
    define_method("test_#{reader}_for_a_group_not_on_file_is_nil_with_only_its_patients_read") do
      client = replay("group_patients_not_on_file")

      assert_nil G.public_send(reader, "4", NOT_ON_FILE), "#{reader}: no patient is on a group not on file"
      assert_equal [ [ NOT_ON_FILE ] ], sent(client), "#{reader} reads the group's patients alone"
    end
  end
end
