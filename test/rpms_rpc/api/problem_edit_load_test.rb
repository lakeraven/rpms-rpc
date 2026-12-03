# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require "rpms_rpc/api/problem"
require_relative "../captured_replies"

# Problem.edit_load reads ORQQPL EDIT LOAD (EDLOAD^ORQQPL1): the problem's
# fields as GETFLDS^GMPLEDT3 reads them, in two sets, NEW and ORG, one
# TYPE $C(254) FIELD $C(254) VALUE line per field, then the notes the provider
# wrote at the institution. Every reply is
# test/fixtures/captured_replies/problem-edit-load.yml, captured from a
# container of bcer-9.0-20261203-78e84d9-ydb as PROFILE,MD (DUZ 206), at
# DEMO IHS CLINIC (INSTITUTION 7819) (rpms-rpc#957).
class ProblemEditLoadTest < Minitest::Test
  SLUG = "problem-edit-load"
  FIELDS = RpmsRpc::Mappings::PROBLEM_EDIT_LOAD_FIELDS

  def teardown = RpmsRpc.reset!

  def replay(flow)
    client = CapturedReplies::ReplayCiaClient.new(CapturedReplies.flow_script(SLUG, flow))
    RpmsRpc.configure { |cfg| cfg.client = client }
    client
  end

  def calls(client) = client.calls.reject { |c| c[:rpc] == :create_context }.map { |c| [ c[:rpc], c[:params] ] }

  # The [DFN, problem IEN, provider DUZ] a flow asked for, from the calls it made.
  def asked(flow)
    list, load = CapturedReplies.flow_calls(SLUG, flow)
    [ list.last.first, load&.last&.first, load&.last&.at(1) ]
  end

  # Every field empty, as the seeded problem and the filed one leave most of them.
  def empty_fields = FIELDS.values.to_h { |name, _| [ name, nil ] }

  # Seeded problem 1, DEMO,PATIENT TWO's (DFN 99902): DIAGNOSIS 503126 (E11.9),
  # its narrative, CHRONIC, onset 4/10/23, DEMO,DOCTOR responsible, no note.
  def test_edit_load_reads_every_field_of_a_seeded_problem
    client = replay("edit_load_seed")

    loaded = RpmsRpc::Problem.edit_load(99_902, 1, provider_duz: 206, institution_ien: 7819)

    expected = empty_fields.merge(
      diagnosis: { ien: 503_126, name: "E11.9" },
      date_last_modified: Time.new(2026, 12, 3, 2, 22, 37),
      provider_narrative: { ien: 1, name: "*TYPE 2 DIABETES MELLITUS" },
      date_entered: Date.new(2026, 12, 3),
      status: { code: "A", name: "CHRONIC" },
      date_of_onset: Date.new(2023, 4, 10),
      responsible_provider: { ien: 12, name: "DEMO,DOCTOR" },
      date_recorded: Date.new(2026, 12, 3),
      notes: []
    )
    assert_equal({ new: expected, original: expected }, loaded)
    assert_equal [ [ "ORQQPL LIST", [ "99902", "" ] ], [ "ORQQPL EDIT LOAD", [ "1", "206", "7819" ] ] ], calls(client)
  end

  # The problem setup filed through BGOPROB SET (CONDITION P, PRIORITY C from
  # the Chronic status) and removed with a reason, which ORQQPL DELETE files as
  # PROFILE,MD's note at 7819. Its NOTE FACILITY entry is the problem's first.
  def test_edit_load_reads_the_note_the_provider_wrote
    client = replay("edit_load_filed")
    dfn, ien, = asked("edit_load_filed")

    loaded = RpmsRpc::Problem.edit_load(dfn, ien, provider_duz: 206, institution_ien: 7819)

    note = { number: 1, facility_entry: 1, narrative: "Entered in error", status: "A", date_added: Date.new(2026, 12, 3),
             author: { ien: 206, name: "PROFILE,MD" }, entered_in_error_by: nil, reason_entered_in_error: nil, entered_by: nil }
    expected = empty_fields.merge(
      diagnosis: { ien: 504_091, name: "F32.9" },
      date_last_modified: Time.new(2026, 12, 3),
      provider_narrative: { ien: 25, name: "*SYNTH CAPTURE EDIT LOAD" },
      date_entered: Date.new(2026, 12, 3),
      status: { code: "A", name: "CHRONIC" },
      date_of_onset: Date.new(2026, 11, 1),
      condition: "P",
      priority: { code: "C", name: "CHRONIC" },
      notes: [ note ]
    )
    assert_equal({ new: expected, original: expected }, loaded)
    assert_equal [ "ORQQPL LIST", "ORQQPL EDIT LOAD" ], calls(client).map(&:first)
  end

  # GETFLDS keeps only the notes GMPROV wrote (GMPLEDT3.m:57): asked as
  # DEMO,DOCTOR (DUZ 12), the same problem has the same fields and no note.
  def test_edit_load_sends_only_the_notes_the_provider_wrote
    replay("edit_load_filed")
    dfn, ien, = asked("edit_load_filed")
    as_author = RpmsRpc::Problem.edit_load(dfn, ien, provider_duz: 206, institution_ien: 7819)
    client = replay("edit_load_filed_another_provider")

    loaded = RpmsRpc::Problem.edit_load(dfn, ien, provider_duz: 12, institution_ien: 7819)

    assert_equal [], loaded[:new][:notes]
    assert_equal [], loaded[:original][:notes]
    assert_equal as_author[:new].merge(notes: []), loaded[:new]
    assert_equal [ "ORQQPL EDIT LOAD", [ ien, "12", "7819" ] ], calls(client).last
  end

  # Each set of every captured reply carries each field of the table, once,
  # then the note count and the notes: the table names the whole reply. The
  # raw reply opens with CIA's header, up to its NUL.
  def test_the_field_table_names_every_field_the_reply_carries
    loads = CapturedReplies.file(SLUG).fetch("captures").select { |c| c["rpc"] == "ORQQPL EDIT LOAD" }
    refute_empty loads

    loads.each do |capture|
      body = capture.fetch("raw_return").b.split("\0".b, 2).last
      lines = body.split("\r".b).map { |line| line.split("\xFE".b, 3) }
      lines.group_by(&:first).each do |type, set|
        fields = set.map { |_, field, _| field.force_encoding(Encoding::UTF_8) }.reject { |f| f.start_with?("10,") }
        assert_equal FIELDS.keys, fields, "#{capture['name']} #{type}"
      end
      assert_equal [ "NEW".b, "ORG".b ], lines.map(&:first).uniq, capture["name"]
    end
  end
end
