# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "open3"
require_relative "../../tools/rpc_coverage/rpc_coverage"
require_relative "../rpms_rpc/pinned_rpcs_test_helper"

# rake rpc:coverage (rpms-rpc#270): the computation and every gate, on tiny fixtures.
class RpcCoverageTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("rpc-coverage")
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def write(name, text)
    path = File.join(@dir, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
    path
  end

  def registry(*names, header: "# source: fixture\n")
    RpcCoverage.load_registry(write("registry/bcer-test.txt", header + names.join("\n") + "\n"))
  end

  def evidence(rpcs)
    { "backend" => "fixture", "runs" => [ { "at" => "2026-09-24T00:00:00Z" } ], "rpcs" => rpcs }
  end

  def report(reg, declared: {}, rpcs: {}, exclusions: {})
    RpcCoverage.compute(registry: reg, declared: declared, evidence: evidence(rpcs),
                        exclusions: exclusions, backend: "fixture")
  end

  # --- the number ------------------------------------------------------------------------------

  def test_covered_means_a_live_ok_on_a_registered_name
    reg = registry("A ONE", "A TWO", "B ONE", "C ONE")
    r = report(reg, declared: { "A ONE" => [ "x:1" ], "A TWO" => [ "x:2" ], "PHANTOM X" => [ "x:3" ] },
                    rpcs: { "A ONE" => { "outcome" => "ok" }, "A TWO" => { "outcome" => "error", "error" => "M ERR" },
                            "PHANTOM X" => { "outcome" => "error", "error" => "Unknown remote procedure" } })
    assert_equal 1, r.covered
    assert_equal 4, r.denominator
    assert_in_delta 25.0, r.percent
    assert_equal({ "covered" => 1, "live_error" => 1, "not_declared" => 2 }, r.counts)
    assert_equal [ "PHANTOM X" ], r.unregistered_used
    assert_equal 2, r.declared_registered
    assert_equal "RPC coverage: 25.0% (1 / 4 registered on bcer-test; 0 excluded) · declared 2 · unregistered names used 1",
                 r.one_liner
  end

  def test_declared_but_never_sent_live_is_declared_untested
    r = report(registry("A ONE"), declared: { "A ONE" => [ "lib/x.rb:9" ] })
    assert_equal [ { name: "A ONE", status: "declared_untested", detail: "lib/x.rb:9" } ], r.rows
  end

  def test_exclusions_leave_the_denominator_and_show_their_reason
    r = report(registry("A ONE", "A TWO"), rpcs: { "A ONE" => { "outcome" => "ok" } },
                                            exclusions: { "A TWO" => "no_routine_on_image" })
    assert_equal 1, r.denominator
    assert_equal 1, r.excluded
    assert_in_delta 100.0, r.percent
    assert_equal "excluded:no_routine_on_image", r.rows.last[:status]
  end

  def test_tsv_has_every_registered_rpc_once_under_a_header_with_the_numbers
    r = report(registry("A ONE", "A TWO", "B ONE"), rpcs: { "A ONE" => { "outcome" => "ok" } })
    lines = r.tsv.lines(chomp: true)
    assert_equal "# #{r.one_liner}", lines.first
    body = lines.drop_while { |l| l.start_with?("#") }.drop(1)
    assert_equal %w[A\ ONE A\ TWO B\ ONE], body.map { |l| l.split("\t").first }
    assert_equal "covered", body.first.split("\t")[1]
  end

  # --- gates -----------------------------------------------------------------------------------

  def test_the_coverage_number_never_fails_the_task
    r = report(registry("A ONE", "A TWO", "A THREE", "A FOUR"), rpcs: { "A ONE" => { "outcome" => "ok" } })
    assert_empty RpcCoverage.gate_problems(r, max_unregistered: 0)
  end

  def test_a_drop_below_the_recorded_value_is_a_note
    r = report(registry("A ONE", "A TWO", "A THREE", "A FOUR"), rpcs: { "A ONE" => { "outcome" => "ok" } })
    assert_match(/25.00% is below the recorded 25.1%/, RpcCoverage.coverage_notes(r, minimum_percent: 25.1).first)
  end

  def test_a_rise_names_the_value_to_record_and_no_change_is_silent
    r = report(registry("A ONE", "A TWO", "A THREE", "A FOUR"), rpcs: { "A ONE" => { "outcome" => "ok" } })
    assert_match(/rose to 25.0%: set minimum_percent: 25.0/, RpcCoverage.coverage_notes(r, minimum_percent: 20.0).first)
    assert_empty RpcCoverage.coverage_notes(r, minimum_percent: 25.0)
  end

  def test_too_many_unregistered_names_fails
    r = report(registry("A ONE"), declared: { "X ONE" => [ "a" ], "X TWO" => [ "b" ] })
    assert_empty RpcCoverage.gate_problems(r, max_unregistered: 2)
    assert_match(/2 unregistered names used, over the maximum 1/, RpcCoverage.gate_problems(r, max_unregistered: 1).first)
  end

  def test_exclusion_of_an_unregistered_name_fails
    problems = RpcCoverage.exclusion_problems({ "NOT HERE" => "gui_plumbing" }, registry("A ONE"))
    assert_match(/"NOT HERE" is not registered/, problems.first)
  end

  def test_exclusion_with_an_unknown_reason_fails
    problems = RpcCoverage.exclusion_problems({ "A ONE" => "too_hard" }, registry("A ONE"))
    assert_match(/unknown reason "too_hard"/, problems.first)
  end

  def test_every_unreachable_reason_is_accepted
    reg = registry("A ONE", "A TWO", "A THREE", "A FOUR", "A FIVE")
    exclusions = { "A ONE" => "no_routine_on_image", "A TWO" => "no_entry_point_on_image",
                   "A THREE" => "inactive_on_image", "A FOUR" => "no_context", "A FIVE" => "context_out_of_order" }
    assert_empty RpcCoverage.exclusion_problems(exclusions, reg)
  end

  def test_a_reach_class_spelled_as_a_reason_is_still_unknown
    problems = RpcCoverage.exclusion_problems({ "A ONE" => "no-context" }, registry("A ONE"))
    assert_match(/unknown reason "no-context"/, problems.first)
  end

  def test_an_excluded_rpc_that_answered_live_fails_as_a_stale_exclusion
    reg = registry("A ONE", "A TWO")
    ev = evidence("A ONE" => { "outcome" => "ok" }, "A TWO" => { "outcome" => "error", "error" => "no context" })
    problems = RpcCoverage.exclusion_problems({ "A ONE" => "no_context", "A TWO" => "no_context" }, reg, evidence: ev)
    assert_equal [ "exclusion \"A ONE\" (no_context) answered live: the exclusion is stale, remove it" ], problems
  end

  # --- exclusions computed from a release's reach classes (#278, #394, #406, #724) ------------

  P = PinnedRpcsTestHelper

  # A build's rpcs.json of real records (the committed fixture), one per reach class openrpms publishes.
  # The fixture has no RPC in the inactive class, so that one is a real record with its class changed.
  def surface(records)
    dir = P.write_inventory(@dir, P::TAG, records)
    RpmsRpc::Conformance::BuildSurface.load(dir, P::TAG)
  end

  def test_reach_classes_map_to_reasons_and_callable_rpcs_are_not_excluded
    by_class = RpmsRpc::Conformance::BuildSurface::REACH_CLASSES.to_h do |klass|
      rec = klass == "inactive" ? P.record("ORWPT SELECT", reach: { "class" => "inactive" }) : P.record_of_class(klass)
      [ klass, rec ]
    end
    s = surface(by_class.values)
    expected = RpcCoverage::REACH_REASONS.to_h { |klass, reason| [ by_class.fetch(klass)["name"], reason ] }
    assert_equal expected, RpcCoverage.unreachable_from_surface(s)
    assert_equal 7, s.rpcs.size
  end

  # Every reach class openrpms publishes is either callable or mapped to a reason: a class added
  # upstream is a decision here, not a silent pass.
  def test_every_reach_class_is_callable_or_has_a_reason
    classes = RpmsRpc::Conformance::BuildSurface::REACH_CLASSES
    assert_equal classes.sort, (RpcCoverage::REACH_REASONS.keys + RpmsRpc::Conformance::BuildSurface::CALLABLE).sort
    RpcCoverage::REACH_REASONS.each_value { |r| assert RpcCoverage::EXCLUSION_REASONS.key?(r), r }
  end

  def test_a_reach_class_the_reader_does_not_know_fails
    assert_raises(RpmsRpc::Conformance::BuildSurface::Error) { surface([ P.record("ORWPT SELECT", reach: { "class" => "maybe-callable" }) ]) }
  end

  def test_regenerating_keeps_reviewed_exclusions_and_only_registered_names
    reg = registry("A ONE", "A TWO", "A THREE")
    current = { "A ONE" => "gui_plumbing", "A THREE" => "no_context" }
    unreachable = { "A ONE" => "no_context", "A TWO" => "no_routine_on_image", "NOT REGISTERED" => "no_context" }
    result = RpcCoverage.regenerate_exclusions(current, unreachable, reg)
    assert_equal({ "A ONE" => "gui_plumbing", "A TWO" => "no_routine_on_image" }, result.exclusions,
                 "the reviewed reason stays; A THREE is callable now, so its generated exclusion goes")
    assert_equal [ "NOT REGISTERED" ], result.not_in_registry
  end

  def test_exclusions_for_adds_the_computed_reasons_to_the_reviewed_ones
    s = surface([ P.record_of_class("no-context"), P.record("ORWPT SELECT") ])
    reg = RpcCoverage.load_registry(File.join(@dir, P::TAG, "#{P::TAG}-rpcs.json"))
    no_context = P.record_of_class("no-context")["name"]
    result = RpcCoverage.exclusions_for({ "ORWPT SELECT" => "gui_plumbing" }, s, reg)
    assert_equal({ no_context => "no_context", "ORWPT SELECT" => "gui_plumbing" }, result.exclusions)
  end

  def test_the_committed_file_holds_reviewed_reasons_only
    assert_empty RpcCoverage.reviewed_problems({ "A ONE" => "gui_plumbing", "A TWO" => "write_needs_fixture" })
    problems = RpcCoverage.reviewed_problems({ "A THREE" => "no_context" })
    assert_match(/"A THREE" has reason "no_context": exclusions.yml holds only reviewed reasons/, problems.join)
    assert_equal %w[gui_plumbing write_needs_fixture legacy_tier stock_defect callee_not_public], RpcCoverage::REVIEWED_REASONS
    # The legacy tier lives in data/rpc_tiers/legacy.txt alone (ADR 0004), never copied into exclusions.yml.
    assert_equal [ %(exclusion "A FOUR" has reason legacy_tier: the legacy tier is data/rpc_tiers/legacy.txt, not exclusions.yml) ],
                 RpcCoverage.reviewed_problems({ "A FOUR" => "legacy_tier" })
  end

  def test_registry_with_duplicates_or_over_long_names_fails
    problems = RpcCoverage.registry_problems(registry("A ONE", "A ONE", "THIS NAME IS FAR LONGER THAN THIRTY"))
    assert(problems.any? { |p| p.include?("duplicate names: A ONE") })
    assert(problems.any? { |p| p.include?("over 30 chars") })
  end

  def test_empty_registry_fails
    assert_match(/has no names/, RpcCoverage.registry_problems(registry).first)
  end

  def test_registry_header_comments_are_not_names
    reg = registry("A ONE", header: "# source: x\n# sha256: y\n")
    assert_equal [ "A ONE" ], reg.names
    assert_equal 2, reg.header.size
  end

  def test_evidence_carrying_a_sign_on_code_fails
    ev = evidence("A ONE" => { "outcome" => "ok", "error" => "user SECRETCODE" })
    assert_equal [ "live evidence contains a sign-on code" ], RpcCoverage.evidence_problems(ev, secrets: [ "SECRETCODE" ])
    assert_empty RpcCoverage.evidence_problems(ev, secrets: [ nil, "" ])
  end

  def test_evidence_schema_is_closed_so_no_key_can_carry_a_credential
    ev = evidence({}).merge("access" => "X")
    ev["runs"].first["verify"] = "Y"
    problems = RpcCoverage.evidence_problems(ev)
    assert(problems.any? { |p| p.include?("unexpected keys: access") })
    assert(problems.any? { |p| p.include?("run 0 has unexpected keys: verify") })
  end

  def test_evidence_outcome_must_be_ok_or_error
    assert_match(/outcome "maybe"/, RpcCoverage.evidence_problems(evidence("A ONE" => { "outcome" => "maybe" })).first)
  end

  # --- the evidence file: stable bytes, small diffs ---------------------------------------------

  BUILD = "bcer-9.0-20261130-3607119-iris"
  OUTCOMES = {
    "XWB IM HERE" => { "outcome" => "ok" },
    "ORWU HASKEY" => { "outcome" => "ok" },
    "BSDX RESOURCES" => { "outcome" => "error", "error" => "RpcTimeoutError: timed out after 30s" },
    "AMHG GET VISITS" => { "outcome" => "error", "error" => "4 Access denied for remote procedure: AMHG GET VISITS" }
  }.freeze

  def run_meta(at, rev: "abc1234", tally: { "ok" => 2, "broker-error" => 1, "session-dropped" => 1 })
    { "tally" => tally, "signons" => 1, "role" => "provider", "rpms_rpc" => "0.3.1 @ #{rev}", "cases" => 4,
      "context" => "CIAV VUECENTRIC (sign-on)", "at" => at }
  end

  # Writes one run as live_runner.rb does, to NAME in the test's directory.
  def write_run(name, meta, outcomes)
    path = File.join(@dir, name)
    File.write(path, RpcCoverage.evidence_json(RpcCoverage.evidence_document(BUILD, meta, outcomes)))
    path
  end

  # What `diff -U0` (and so a GitHub diff) shows between two runs' files: [removed lines, added lines].
  def diff_lines(before, after)
    out, = Open3.capture2("diff", "-U0", before, after)
    lines = out.lines.reject { |l| l.start_with?("---", "+++", "@@") }
    [ lines.grep(/\A-/).map { |l| l[1..].strip }, lines.grep(/\A\+/).map { |l| l[1..].strip } ]
  end

  def test_the_file_is_canonical_sorted_indented_and_ends_in_a_newline
    text = RpcCoverage.evidence_json(RpcCoverage.evidence_document(BUILD, run_meta("t1"), OUTCOMES.to_a.reverse.to_h))
    assert text.end_with?("}\n")
    doc = JSON.parse(text)
    assert_equal %w[backend rpcs runs], doc.keys
    assert_equal OUTCOMES.keys.sort, doc["rpcs"].keys
    assert_equal doc["runs"].first.keys.sort, doc["runs"].first.keys
    assert_equal doc["runs"].first["tally"].keys.sort, doc["runs"].first["tally"].keys
    assert_includes text.lines, %(    "AMHG GET VISITS": {\n), "two spaces per level"
    shuffled = RpcCoverage.evidence_document(BUILD, run_meta("t1").to_a.reverse.to_h, OUTCOMES.to_a.shuffle(random: Random.new(7)).to_h)
    assert_equal text, RpcCoverage.evidence_json(shuffled), "the same evidence in any key order gives the same bytes"
  end

  # The maintainer's test: a re-run with the same outcomes changes only the run's header.
  def test_a_rerun_with_the_same_outcomes_changes_only_the_run_header
    before = write_run("before.json", run_meta("2026-11-30T23:00:00Z"), OUTCOMES)
    after = write_run("after.json", run_meta("2026-12-01T09:30:00Z", rev: "def5678"), OUTCOMES.to_a.reverse.to_h)
    assert_equal [ [ %("at": "2026-11-30T23:00:00Z",), %("rpms_rpc": "0.3.1 @ abc1234",) ],
                   [ %("at": "2026-12-01T09:30:00Z",), %("rpms_rpc": "0.3.1 @ def5678",) ] ],
                 diff_lines(before, after)
    again = write_run("again.json", run_meta("2026-11-30T23:00:00Z"), OUTCOMES.to_a.reverse.to_h)
    assert_equal File.read(before), File.read(again), "the same run gives the same bytes"
  end

  # ... and one RPC changing its outcome changes only that RPC's lines, plus the header.
  def test_one_rpc_changing_outcome_changes_only_its_lines_and_the_header
    before = write_run("before.json", run_meta("2026-11-30T23:00:00Z"), OUTCOMES)
    answered = OUTCOMES.merge("BSDX RESOURCES" => { "outcome" => "ok" })
    after = write_run("after.json", run_meta("2026-12-01T09:30:00Z", tally: { "ok" => 3, "broker-error" => 1 }), answered)
    removed, added = diff_lines(before, after)
    assert_equal [ %("error": "RpcTimeoutError: timed out after 30s",), %("outcome": "error"),
                   %("at": "2026-11-30T23:00:00Z",), %("ok": 2,), %("session-dropped": 1) ], removed
    assert_equal [ %("outcome": "ok"), %("at": "2026-12-01T09:30:00Z",), %("ok": 3) ], added
  end

  # The registry rpc:coverage reads is a release's own rpcs.json (#222, #406); its tag is the
  # document's.
  def test_load_registry_reads_a_release_rpcs_json
    reg = RpcCoverage.load_registry(P::PATH)
    assert_equal P::TAG, reg.tag
    assert_equal P.pinned_doc["rpcs"].map { |r| r["name"] }, reg.names
    assert_equal reg.names, reg.surface.names
    assert_empty RpcCoverage.registry_problems(reg)
  end

  # openrpms bin/rpms_rpc_live_score.rb scores a release's live evidence against a names file it
  # writes from that release's broker dump (NAME first on each line); the tag is the file name's.
  def test_load_registry_reads_the_names_file_rpms_ops_scores_with
    reg = RpcCoverage.load_registry(write("live/local-ydb.txt", "XWB ECHO STRING\nBPC GETLABVISITDATA\n"))
    assert_equal [ "XWB ECHO STRING", "BPC GETLABVISITDATA" ], reg.names
    assert_equal "local-ydb", reg.tag
    assert_nil reg.surface
  end

  # --- declared names --------------------------------------------------------------------------

  def test_declared_names_reads_mappings_and_rpc_literals
    root = File.join(@dir, "repo")
    write("repo/lib/rpms_rpc/mappings/a.rb", %(DataMapper.define(:a) do |m|\n  m.rpc "A ONE"\nend\n))
    write("repo/lib/rpms_rpc/api/x.rb", %(OTHER = "NOT AN RPC"\nraise Error, "RPC FAILED HERE"\n))
    write("repo/lib/rpms_rpc/cia_client.rb", %(pk("RPC"), pk("CIANBRPC AUTH")\nSIGNON = "CIANB MAIN MENU"\n))
    write("repo/lib/rpms_rpc/api/y.rb", %(client.call_rpc("API SENDS")\n))
    names = RpcCoverage.declared_names(root).keys.sort
    assert_equal [ "A ONE", "API SENDS", "CIANBRPC AUTH" ], names
  end

  # The committed exclusions are reviewed decisions only (#724): the reach-derived ones are computed
  # per release, so none of them is written down to go stale.
  def test_the_committed_exclusions_are_reviewed_decisions_only
    root = File.expand_path("../..", __dir__)
    reviewed = RpcCoverage.load_exclusions(File.join(root, "data/rpc_coverage/exclusions.yml"))
    assert_empty RpcCoverage.reviewed_problems(reviewed)
  end

  # On the release under test, the registry and every exclusion (reviewed and computed) pass their own
  # gates. The committed live evidence is checked in role_evidence_test.rb.
  def test_the_release_under_test_and_its_exclusions_pass_their_own_gates
    inv = ReleaseUnderTest.inventory(self)
    root = File.expand_path("../..", __dir__)
    reg = RpcCoverage.load_registry(inv.rpcs_json)
    assert_empty RpcCoverage.registry_problems(reg)
    reviewed = RpcCoverage.load_exclusions(File.join(root, "data/rpc_coverage/exclusions.yml"))
    result = RpcCoverage.exclusions_for(reviewed, inv.surface, reg)
    assert_empty RpcCoverage.exclusion_problems(result.exclusions, reg)
    assert_empty result.not_in_registry
    assert_equal inv.surface.uncallable.size, (result.exclusions.keys - reviewed.keys).size,
                 "every RPC the release's reach classes call uncallable is excluded"
  end
end
