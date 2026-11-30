# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require_relative "../../tools/rpc_coverage/rpc_coverage"
require_relative "../../tools/rpc_coverage/html_report"

# RPC coverage recorded per test role (README, Test roles). The number is what the roles other than the
# operator got answered; the operator's run, which XUPROGMODE answers under every option, only classifies
# what they could not reach.
class RpcCoverageRoleEvidenceTest < Minitest::Test
  ROLES = RpmsRpc::TestRoles

  def setup
    @dir = Dir.mktmpdir("rpc-coverage-roles")
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def registry(*names)
    path = File.join(@dir, "bcer-test.txt")
    File.write(path, "# source: fixture\n#{names.join("\n")}\n")
    RpcCoverage.load_registry(path)
  end

  def evidence(rpcs, role: nil)
    run = { "at" => "2026-11-22T00:00:00Z" }
    run["role"] = role if role
    { "backend" => "fixture", "runs" => [ run ], "rpcs" => rpcs }
  end

  def ok = { "outcome" => "ok" }
  def err(text = "boom") = { "outcome" => "error", "error" => text }

  # Provider: A covered, B access denied, C M error, D timed out, E/F never sent.
  # Operator: A ok, B ok, C same M error, D ok, E ok, F error.
  def report(operator: :default)
    reg = registry("A ONE", "B DENIED", "C BROKEN", "D TIMEOUT", "E UNSENT", "F UNSENT", "G NOWHERE", "H EXCLUDED")
    provider = evidence({ "A ONE" => ok, "B DENIED" => err("4 Access denied for remote procedure: B DENIED"),
                          "C BROKEN" => err("LVUNDEF"), "D TIMEOUT" => err("RpcTimeoutError: timed out after 30s") },
                        role: "provider")
    if operator == :default
      operator = evidence({ "A ONE" => ok, "B DENIED" => ok, "C BROKEN" => err("LVUNDEF"), "D TIMEOUT" => ok,
                            "E UNSENT" => ok, "F UNSENT" => err, "H EXCLUDED" => ok }, role: "operator")
    end
    RpcCoverage.compute(registry: reg, declared: { "E UNSENT" => [ "lib/x.rb:1" ], "F UNSENT" => [ "lib/x.rb:2" ] },
                        evidence: provider, exclusions: { "H EXCLUDED" => "gui_plumbing" }, backend: "fixture",
                        operator: operator, as: "provider")
  end

  # --- who a run signs on as ---------------------------------------------------------------------

  def test_role_names_a_test_role_and_nothing_else
    assert_equal :provider, RpcCoverage.run_role("ROLE" => "provider").name
    assert_match(/ROLE is not set/, assert_raises(RpcCoverage::Error) { RpcCoverage.run_role({}) }.message)
    assert_match(/ROLE="admin" is not a test role/, assert_raises(RpcCoverage::Error) { RpcCoverage.run_role("ROLE" => "admin") }.message)
  end

  # The gates' old settings fail by name, pointing at the role to set.
  def test_a_retired_persona_is_refused_naming_the_role
    e = assert_raises(RpcCoverage::Error) { RpcCoverage.run_role("PERSONA" => "least_privilege", "ROLE" => "provider") }
    assert_match(/PERSONA=least_privilege is retired/, e.message)
    e = assert_raises(RpcCoverage::Error) { RpcCoverage.run_role("PERSONA" => "PROV123") }
    assert_match(/set ROLE=provider/, e.message)
  end

  def test_the_pair_is_the_roles_unless_the_target_gives_its_own
    provider = ROLES.fetch(:provider)
    assert_equal [ "PMD123", "PMD123!!" ], RpcCoverage.sign_on_pair(provider, {})
    assert_equal [ "OTHER", "OTHER!!" ], RpcCoverage.sign_on_pair(provider, "RPMS_ACCESS" => "OTHER", "RPMS_VERIFY" => "OTHER!!")
    operator = ROLES.fetch(:operator)
    assert_equal %w[SYS123 RPMS.000], RpcCoverage.sign_on_pair(operator, {}), "the -demo image's published operator pair"
    assert_equal [ "SYS123", "v" ], RpcCoverage.sign_on_pair(operator, "RPMS_VERIFY" => "v")
  end

  # rpms-rpc#951: the live runner's read timeout is the client's VISTA_RPC_TIMEOUT, 30 when unset,
  # and the case guard stays above it.
  def test_the_read_timeout_is_vista_rpc_timeout_and_the_case_guard_stays_above_it
    assert_equal 30, RpcCoverage.read_timeout({})
    assert_equal 30, RpcCoverage.read_timeout("VISTA_RPC_TIMEOUT" => " ")
    assert_equal 90, RpcCoverage.read_timeout("VISTA_RPC_TIMEOUT" => "90")
    assert_raises(ArgumentError) { RpcCoverage.read_timeout("VISTA_RPC_TIMEOUT" => "soon") }

    assert_equal 45, RpcCoverage.case_timeout({})
    assert_equal 120, RpcCoverage.case_timeout({ "VISTA_RPC_TIMEOUT" => "90", "CASE_TIMEOUT" => "120" })
    assert_equal 105, RpcCoverage.case_timeout({ "VISTA_RPC_TIMEOUT" => "90" }), "read + 15 when CASE_TIMEOUT would fire first"
    assert_equal 45, RpcCoverage.case_timeout({ "VISTA_RPC_TIMEOUT" => "1" })
  end

  def test_holds_progmode_reads_the_orwu_haskey_reply_lines
    assert RpcCoverage.holds_progmode?([ "1" ])
    refute RpcCoverage.holds_progmode?([ "0" ])
    refute RpcCoverage.holds_progmode?([])
    refute RpcCoverage.holds_progmode?([ "4 Access denied for remote procedure: ORWU HASKEY" ])
  end

  # The account is the role's, and holds XUPROGMODE exactly when its row says so; anything else is refused.
  def test_a_run_under_a_roles_name_must_be_that_roles_account
    provider = ROLES.fetch(:provider)
    operator = ROLES.fetch(:operator)
    assert_nil RpcCoverage.signed_on_problem(provider, user: "PROFILE,MD", holds_progmode: false)
    assert_nil RpcCoverage.signed_on_problem(operator, user: "MANAGER,SYSTEM", holds_progmode: true)
    assert_match(/ROLE=provider signed on as PROVIDER,TEST, not PROFILE,MD/,
                 RpcCoverage.signed_on_problem(provider, user: "PROVIDER,TEST", holds_progmode: false))
    assert_match(/holds XUPROGMODE, which its row does not give it/,
                 RpcCoverage.signed_on_problem(provider, user: "PROFILE,MD", holds_progmode: true))
    assert_match(/does not hold XUPROGMODE, which its row says it holds/,
                 RpcCoverage.signed_on_problem(operator, user: "MANAGER,SYSTEM", holds_progmode: false))
  end

  # --- where each role's evidence lives ---------------------------------------------------------

  # One file per engine and role, named for neither a build nor a date, so it keeps its name from one
  # build to the next and GitHub diffs it as one file.
  def test_each_engine_and_role_has_its_own_file_whatever_the_build
    assert_equal "iris", RpcCoverage.engine_of("bcer-9.0-20261130-3607119-iris")
    assert_equal "ydb", RpcCoverage.engine_of("bcer-9.0-20261124-60d39b6-ydb")
    assert_nil RpcCoverage.engine_of("local-ydb-0930")
    assert_nil RpcCoverage.engine_of(nil)
    assert_equal "/d/iris.provider.json", RpcCoverage.evidence_path("/d", "iris", "provider")
    assert_equal "/d/ydb.operator.json", RpcCoverage.evidence_path("/d", "ydb", :operator)
  end

  def test_a_file_whose_runs_name_another_role_is_refused
    assert_match(/run 0 is "operator", not "provider"/,
                 RpcCoverage.evidence_problems(evidence({}, role: "operator"), role: "provider").first)
    assert_match(/run 0 is nil, not "provider"/, RpcCoverage.evidence_problems(evidence({}), role: "provider").first)
  end

  def test_the_closed_schema_and_secrets_check_hold_for_every_role
    ev = evidence({ "A ONE" => err("SECRETCODE") }, role: "operator").merge("verify" => "x")
    problems = RpcCoverage.evidence_problems(ev, secrets: [ "SECRETCODE" ], role: "operator")
    assert(problems.any? { |p| p.include?("unexpected keys: verify") })
    assert_includes problems, "live evidence contains a sign-on code"
  end

  # --- what rake rpc:coverage reads -------------------------------------------------------------

  def write(name, doc) = File.write(File.join(@dir, name), JSON.generate(doc))

  def test_every_role_but_the_operator_makes_the_number
    build = "bcer-9.0-20261130-3607119-iris"
    write("iris.provider.json", evidence({ "A" => ok, "B" => err }, role: "provider").merge("backend" => build))
    write("iris.scheduler.json", evidence({ "B" => ok, "C" => err }, role: "scheduler").merge("backend" => build))
    write("iris.operator.json", evidence({ "D" => ok }, role: "operator").merge("backend" => build))
    write("ydb.provider.json", evidence({ "Z" => ok }, role: "provider").merge("backend" => "bcer-9.0-20261124-60d39b6-ydb"))
    got = RpcCoverage.coverage_inputs(@dir, "iris")
    assert_equal "provider, scheduler", got[:as]
    assert_equal({ "A" => "ok", "B" => "ok", "C" => "error" }, got[:evidence]["rpcs"].transform_values { |e| e["outcome"] })
    assert_equal "operator", got[:operator_as]
    assert_equal [ "D" ], got[:operator]["rpcs"].keys
    assert_empty got[:problems]
    assert_equal({ "iris.operator.json" => build, "iris.provider.json" => build, "iris.scheduler.json" => build },
                 got[:builds].sort.to_h, "each file names its build; the other engine's file is not read")
  end

  def test_with_no_roles_file_but_the_operators_there_is_no_number
    write("iris.operator.json", evidence({ "D" => ok }, role: "operator"))
    assert_nil RpcCoverage.coverage_inputs(@dir, "iris")
    assert_nil RpcCoverage.coverage_inputs(@dir, "ydb")
  end

  def test_a_file_under_one_roles_name_holding_anothers_runs_is_a_problem
    write("iris.provider.json", evidence({ "A" => ok }, role: "scheduler"))
    assert_match(/iris.provider.json: live evidence run 0 is "scheduler", not "provider"/,
                 RpcCoverage.coverage_inputs(@dir, "iris")[:problems].first)
  end

  # The committed evidence (data/rpc_coverage/live/, public in this repo) passes the checks rake rpc:coverage
  # holds it to: the closed schema, a run under the file's own role, and no role's published sign-on code
  # anywhere in it. Its bytes are canonical, so the next run's diff shows only what changed.
  def test_the_committed_evidence_passes_its_checks_and_is_canonical
    files = Dir[File.join(RpcCoverage::EVIDENCE_DIR, "*.json")].sort
    refute_empty files, "no committed evidence in #{RpcCoverage::EVIDENCE_DIR}"
    codes = ROLES.names.flat_map { |name| ROLES.fetch(name).pair }.compact
    files.each do |path|
      engine, role = File.basename(path, ".json").split(".", 2)
      ev = JSON.parse(File.read(path))
      assert_equal engine, RpcCoverage.engine_of(ev["backend"]), "#{path}: its backend is a #{engine} release tag"
      assert_includes ROLES.names.map(&:to_s), role, "#{path} is named <engine>.<role>.json"
      assert_empty RpcCoverage.evidence_problems(ev, secrets: codes, role: role), path
      assert_equal 1, ev["runs"].size, "#{path} holds the latest run only"
      assert_equal RpcCoverage.evidence_json(ev), File.read(path), "#{path} is not in canonical form (RpcCoverage.evidence_json)"
    end
  end

  # --- the operator's evidence never changes the number -----------------------------------------

  def test_the_number_is_the_same_with_or_without_the_operators_evidence
    with = report
    without = report(operator: nil)
    assert_equal 1, with.covered
    assert_equal with.one_liner, without.one_liner
    assert_includes with.one_liner, "as provider"
    assert_equal with.counts, without.counts
    assert_in_delta without.percent, with.percent
  end

  def test_each_uncovered_rpc_gets_an_operator_class
    by_name = report.rows.to_h { |r| [ r[:name], r[:operator] ] }
    assert_equal({ "A ONE" => nil, "B DENIED" => "permission_gap", "C BROKEN" => "errors_for_both",
                   "D TIMEOUT" => "permission_gap", "E UNSENT" => "operator_only",
                   "F UNSENT" => "errors_as_operator", "G NOWHERE" => "untested_as_operator",
                   "H EXCLUDED" => nil }, by_name)
  end

  def test_the_summary_prints_the_permission_gap_count_and_names
    r = report
    assert_equal [ "B DENIED", "D TIMEOUT" ], r.permission_gaps
    text = r.operator_lines.join("\n")
    assert_includes text, "permission gaps (answer only for the operator): 2"
    assert_includes text, "B DENIED"
    assert_includes text, "operator_only"
    assert_equal({ present: true, as: "operator",
                   counts: { "errors_as_operator" => 1, "errors_for_both" => 1, "permission_gap" => 2,
                             "operator_only" => 1, "untested_as_operator" => 1 },
                   permission_gaps: [ "B DENIED", "D TIMEOUT" ] }, r.to_h[:operator])
  end

  def test_the_tsv_carries_the_operator_class
    lines = report.tsv.lines(chomp: true)
    assert_equal "name\tstatus\tdetail\toperator", lines.find { |l| l.start_with?("name\t") }
    row = lines.find { |l| l.start_with?("B DENIED\t") }.split("\t", -1)
    assert_equal [ "B DENIED", "live_error", "4 Access denied for remote procedure: B DENIED", "permission_gap" ], row
  end

  def test_the_html_line_shows_the_operator_class
    row = report.rows.find { |r| r[:name] == "B DENIED" }
    assert_match(/B DENIED\s+live_error\s+permission_gap\s+4 Access denied/, RpcCoverage::Html.line_text(row))
  end

  def test_missing_operator_evidence_still_gives_the_number_and_says_so
    r = report(operator: nil)
    assert(r.rows.all? { |row| row[:operator].nil? })
    assert_match(/operator evidence: none/, r.operator_lines.first)
    assert_equal({ present: false }, r.to_h[:operator])
    assert_empty RpcCoverage.gate_problems(r, max_unregistered: 0)
  end
end
