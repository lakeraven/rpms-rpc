# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "tmpdir"
require "fileutils"
require "rpms_rpc"
require_relative "../../tools/rpc_inventory/rpc_inventory"
require_relative "../rpms_rpc/rpcs_v3_fixture"

# tools/rpc_inventory, behind `rake rpc:inventory`. The fixtures are real assets of lakeraven/openrpms as published
# for bcer-9.0-20261116-2a9b3fe on both engines, byte for byte: <tag>-rpcs.json (gzipped with `gzip -9 -n`),
# <tag>-rpms-rpc-live.json, <tag>-harness.json and both <tag>-conformance-<label>.jsonl (-programmer and -least_privilege: they were gated before roles). rpms-rpc's side is this
# checkout, read the way rake rpc:api_coverage reads it.
class RpcInventoryTest < Minitest::Test
  I = RpcInventory
  ROOT = File.expand_path("../..", __dir__)
  DIR = File.expand_path("../fixtures/rpc_inventory", __dir__)
  IRIS = "bcer-9.0-20261116-2a9b3fe-iris"
  YDB = "bcer-9.0-20261116-2a9b3fe-ydb"

  # Read once for the class: each render runs the api_coverage analysis over lib/.
  def self.cached = @cached ||= {}
  def cached(key) = self.class.cached.key?(key) ? self.class.cached[key] : (self.class.cached[key] = yield)
  def releases = cached(:releases) { [ I.load_release(DIR, IRIS), I.load_release(DIR, YDB) ] }
  def coverage = cached(:coverage) { I.coverage(ROOT, surface: releases.last.surface) }
  def files = cached(:files) { I.render(releases, ROOT, cov: coverage) }
  def rows = cached(:rows) { I.rows(releases, coverage, I.clients(ROOT), I.reviewed_exclusions(ROOT)) }
  def row(name) = rows.find { |r| r["rpc"] == name } || flunk("no row for #{name}")

  # The releases are read again from disk; the lib/ analysis is reused (required_rpcs_test pins its output).
  def test_the_same_inputs_give_the_same_bytes
    again = I.render([ I.load_release(DIR, IRIS), I.load_release(DIR, YDB) ], ROOT, cov: coverage)
    assert_equal files.keys, again.keys
    files.each { |name, body| assert body == again[name], "#{name} differs between two runs on the same inputs" }
  end

  def test_one_row_per_registered_rpc_in_byte_order
    csv_lines = files["rpc-inventory.csv"].lines
    assert_equal I::COLUMNS.join(","), csv_lines.first.chomp
    registered, sent_only = rows.partition { |r| [ r["registered_iris"], r["registered_ydb"] ].include?("yes") }
    assert_equal 5592, registered.size
    # An RPC the gem sends that these releases do not register still has its row: LKR FIELD AUDIT came after them (#754).
    assert_equal [ "LKR FIELD AUDIT" ], sent_only.map { |r| r["rpc"] }
    assert_equal rows.map { |r| r["rpc"] }.sort_by(&:b), rows.map { |r| r["rpc"] }
    assert_equal 5594, csv_lines.size
  end

  # A known row on IRIS: ORWU USERINFO is registered and callable, served by CIAV VUECENTRIC, sent by read wrappers
  # that live specs call, and passed the IRIS gate's live run.
  def test_orwu_userinfo_on_iris
    r = row("ORWU USERINFO")
    assert_equal %w[yes client-callable pass], r.values_at("registered_iris", "reach_iris", "live_iris")
    assert_equal "USERINFO^ORWU", r["entry_point"]
    assert_includes r["contexts"].split("; "), "CIAV VUECENTRIC"
    assert_includes r["wrappers"].split("; "), "UserManagement.find"
    assert_includes r["wrapper_paths"].split("; "), "GET /users/{duz}"
    assert_equal %w[read get wrapper], r.values_at("read_write", "operation", "operation_source")
    refute_empty r["live_tests"]
    assert_equal "least_privilege=answered;programmer=answered", r["wire_cases_iris"]
  end

  # A release gated since roles carries -conformance-operator and -provider; with both sets on it (a release
  # gated before roles, then gated again), the roles' records are the ones read. The records are the fixture's
  # own, under the names the gate writes now.
  def test_a_release_gated_since_roles_shows_each_leg_by_its_role
    Dir.mktmpdir("rpc-inventory-roles") do |dir|
      Dir[File.join(DIR, "#{IRIS}-*")].each { |f| FileUtils.cp(f, dir) }
      { "programmer" => "operator", "least_privilege" => "provider" }.each do |legacy, role|
        FileUtils.cp(File.join(DIR, "#{IRIS}-conformance-#{legacy}.jsonl"), File.join(dir, "#{IRIS}-conformance-#{role}.jsonl"))
      end
      release = I.load_release(dir, IRIS)
      assert_equal %w[operator provider], release.cases.keys
      assert_equal "operator=answered;provider=answered", I.wire_cells(release)["ORWU USERINFO"]
      FileUtils.rm(Dir[File.join(dir, "#{IRIS}-conformance-*.jsonl")])
      assert_nil I.case_labels(dir, IRIS)
      assert_empty I.load_release(dir, IRIS).cases
    end
  end

  # An rpcs.v3 release (the real file test/rpms_rpc/rpcs_v3_fixture.rb describes) as the YottaDB side: contexts
  # names the outer options that reach an RPC through a nested option, so CIAV VUECENTRIC shows on an RPC it reaches
  # only through OR CPRS GUI CHART, and the summary says which release carries the nested reach.
  def test_contexts_include_the_nested_reach_of_an_rpcs_v3_release
    Dir.mktmpdir("rpc-inventory-v3") do |dir|
      with_v3 = [ releases.first, I.load_release(RpcsV3Fixture.write(dir), RpcsV3Fixture::TAG) ]
      rs = I.rows(with_v3, coverage, I.clients(ROOT), I.reviewed_exclusions(ROOT))
      iris, ydb = rs.find { |r| r["rpc"] == "GMV ADD VM" }["contexts"].match(/\Airis: (.*); ydb: (.*)\z/).captures.map { |c| c.split("; ") }
      refute_includes iris, "CIAV VUECENTRIC"
      assert_equal (iris + [ "CIAV VUECENTRIC", "MWVS MEDICAL DOMAIN WEB SVCS" ]).sort, ydb
      assert_includes I.markdown(rs, with_v3), "| contexts include nested options (rpcs.v3 `reach.via`) | no | yes |"
    end
  end


  # A known row on YottaDB: ORWRP REPORT TEXT passed on IRIS and failed on YottaDB in the same build's live run.
  def test_orwrp_report_text_fails_on_ydb_only
    r = row("ORWRP REPORT TEXT")
    assert_equal %w[yes yes], r.values_at("registered_iris", "registered_ydb")
    assert_equal "pass", r["live_iris"]
    assert_equal "fail", r["live_ydb"]
  end

  def test_an_rpc_the_live_record_does_not_cover_is_not_run
    r = row("ADE APPT ADD")
    assert_equal %w[no-routine not-run], r.values_at("reach_ydb", "live_ydb")
    assert_empty r["wrappers"]
  end

  # The two registries differ only in the formals BMCRPC2's SETREFRL and UPREF carry on each engine.
  def test_the_engines_register_the_same_rpcs_and_differ_in_formals_only
    d = I.differences(releases)
    assert_empty d[:iris_only]
    assert_empty d[:ydb_only]
    assert_empty d[:reach]
    assert_empty d[:contexts]
    assert_equal [ "BMC ADD REFERRAL", "BMC UPDATE REFERRAL" ], d[:formals].map(&:first)
    assert_includes files["rpc-inventory.md"], "- entry-point formals differs on 2:"
  end

  # CIAVMRPC GETPAR: 31 calls in the 2026-09-23 session and 23 in the 2026-10-21 one (data/rpc_inventory/clients/
  # vuecentric-observed.tsv), 16 in the 2026-09-15 one (data/rpc_tiers/observed/). It is also a reviewed gui_plumbing
  # exclusion, which the column carries beside the reach class.
  def test_vuecentric_calls_and_sessions_sum_the_recorded_sessions
    r = row("CIAVMRPC GETPAR")
    assert_equal %w[observed 70 3 gui_plumbing], r.values_at("vuecentric", "vuecentric_calls", "vuecentric_sessions", "excluded")
    assert_equal %w[observed 6 2], row("BEHOPTCX LAST").values_at("vuecentric", "vuecentric_calls", "vuecentric_sessions")
    named = row("AMHBH ENCOUNTER FORM")
    assert_equal [ "named", "", "" ], named.values_at("vuecentric", "vuecentric_calls", "vuecentric_sessions")
    assert_includes files["rpc-inventory.md"], "`CIAVMRPC GETPAR` (70), `ORWDX DGNM` (64)"
  end

  # Only the reviewed reasons fill the column: an RPC the release's reach classes rule out (ADE APPT ADD has no
  # routine) is blank, since reach_* already says so.
  def test_excluded_carries_the_reviewed_reasons_only
    assert_equal 33, rows.count { |r| r["excluded"] == "gui_plumbing" }
    assert_equal 40, rows.count { |r| r["excluded"] == "legacy_tier" }
    assert_equal 1, rows.count { |r| r["excluded"] == "stock_defect" }
    assert_equal 1, rows.count { |r| r["excluded"] == "callee_not_public" }
    assert_equal [ "", "callee_not_public", "gui_plumbing", "legacy_tier", "stock_defect" ], rows.map { |r| r["excluded"] }.uniq.sort
    assert_equal %w[gui_plumbing write_needs_fixture legacy_tier stock_defect callee_not_public], I::REVIEWED
    assert_equal %w[excluded excluded], row("AMHBH ENCOUNTER FORM").values_at("disposition_iris", "disposition_ydb")
    assert_equal %w[excluded excluded], row("BEHOCIR1 GETCCDS").values_at("disposition_iris", "disposition_ydb")
    assert_equal "", row("ADE APPT ADD")["excluded"]
    assert_includes files["rpc-inventory.md"], "- Excluded by review, not to be wrapped: callee_not_public 1, gui_plumbing 33, legacy_tier 40, stock_defect 1; " \
                                               "sent by a wrapper anyway: `BEHOCIR1 GETCCDS` (callee_not_public)."
  end

  # Every RPC a release registers has exactly one disposition there, the first that holds: excluded by review,
  # unreachable by its reach class, proven (wrapped, and the release's live run passed it), else not yet accounted for.
  def test_the_dispositions_partition_the_registry
    I::ENGINES.each do |e|
      registered = rows.select { |r| r["registered_#{e}"] == "yes" }
      assert_equal 5592, registered.size
      assert registered.all? { |r| I::DISPOSITIONS.key?(r["disposition_#{e}"]) }, "#{e}: an RPC it registers has no disposition"
      assert_equal registered.size, I.tally_dispositions(rows, e).values.sum, "#{e}: the dispositions do not sum to the registered total"
    end
    assert_equal({ "proven" => 45, "excluded" => 75, "unreachable" => 604, "unaccounted" => 4868 }, I.tally_dispositions(rows, "iris"))
    assert_equal({ "proven" => 44, "excluded" => 75, "unreachable" => 604, "unaccounted" => 4869 }, I.tally_dispositions(rows, "ydb"))
    assert_equal %w[proven proven], row("ORWU USERINFO").values_at("disposition_iris", "disposition_ydb")
    assert_equal %w[excluded excluded], row("CIAVMRPC GETPAR").values_at("disposition_iris", "disposition_ydb")
    assert_equal %w[unreachable unreachable], row("ADE APPT ADD").values_at("disposition_iris", "disposition_ydb")
    # Wrapped, passed on IRIS, failed on YottaDB: the difference shows per engine.
    assert_equal %w[proven unaccounted], row("ORWRP REPORT TEXT").values_at("disposition_iris", "disposition_ydb")
    assert_empty I.problems(rows, releases, I.context_clients(ROOT))
    md = files["rpc-inventory.md"]
    assert_includes md, "| **not yet accounted for** | 4868 | 4869 |"
    assert_includes md, "| registered (the sum) | 5592 | 5592 |"
    assert_includes md, "**Not yet accounted for** on either release (4869), VueCentric-observed first, with the recorded calls: `BEHOUSCX HASKEYS` (33),"
  end

  # A map written the way data/rpc_inventory/context-clients.tsv is, smaller: five of the options the releases list.
  SMALL_MAP = <<~TSV
    # Five options and the client each exists for.
    option\tclient\tbasis
    AGGRPC\tPatient Registration GUI\tfixture
    BGPGRPC\tCRS GUI\tfixture
    CIAV VUECENTRIC\tVueCentric\tfixture
    DGRR PATIENT SERVICE QUERY\tunknown\tfixture
    OR CPRS GUI CHART\tCPRS GUI\tfixture
  TSV

  # app_specific names the one application that reaches an RPC (its options, by the map) or uses it (VueCentric's
  # sessions and binaries, lakeraven-ehr, BPRM), from the map alone; over the real releases, with SMALL_MAP in place.
  def test_an_rpc_one_application_alone_reaches_or_uses_is_marked_with_it
    Dir.mktmpdir("rpc-inventory-map") do |dir|
      FileUtils.mkdir_p(File.join(dir, File.dirname(I::CONTEXT_CLIENTS)))
      File.write(File.join(dir, I::CONTEXT_CLIENTS), SMALL_MAP)
      map = I.context_clients(dir)
      rs = I.rows(releases, coverage, I.clients(ROOT).merge(context_clients: map), I.reviewed_exclusions(ROOT))
      marking = ->(name) { (rs.find { |r| r["rpc"] == name } || flunk("no row for #{name}")).values_at("clients", "app_specific", "disposition_iris") }
      # Only its application's option reaches it, and no other client is seen calling it.
      assert_equal [ "CRS GUI", "CRS GUI", "unaccounted" ], marking.("BGPG 06 ALL REPORT")
      # VueCentric's own are marked and stay not yet accounted for: the marking changes no disposition.
      assert_equal [ "VueCentric", "VueCentric", "unaccounted" ], marking.("BEHOUSCX HASKEYS")
      # No option reaches it, and VueCentric's recorded sessions call it.
      assert_equal [ "", "VueCentric", "unaccounted" ], marking.("CIANBRPC CANRUN")
      # One option's client, and another client is seen calling it: VueCentric records it; lakeraven-ehr and BPRM call it.
      assert_equal [ "CPRS GUI", "" ], marking.("TIU CREATE RECORD").first(2)
      assert_equal [ "Patient Registration GUI", "", "unaccounted" ], marking.("AGG PATIENT EDIT CHECK")
      # "unknown" is no application, and an option the map lacks (BQIRPC) gives no client.
      assert_equal [ "unknown", "", "unaccounted" ], marking.("DGRR GET PATIENT SERVICES DATA")
      assert_equal [ "", "", "unaccounted" ], marking.("BQI ACTIVATE HOSP CQ")

      table = I.client_table(rs, "iris")
      assert_equal [ "CRS GUI", "VueCentric" ], table.keys.first(2)
      # The 22 RPCs CRS GUI shares with options this map lacks are its alone here (1626 with the reviewed map).
      assert_equal [ 1648, 1648 ], table["CRS GUI"].values_at("may", "only")
      assert_equal 1, table["a class of clients, or unknown: unknown"]["only"]
      assert_equal 5592, table.values.sum { |c| c["only"] }
      # The map lacks the other options the releases list, so the task fails, naming each.
      assert_includes I.problems(rs, releases, map), "option \"BQIRPC\" (#{IRIS}, #{YDB}) has no row in #{I::CONTEXT_CLIENTS}"
    end
  end

  # Per release, each registered RPC is in exactly one row of the client application table, so the rows sum to the
  # registered total and each disposition column to that disposition's count. An RPC whose marking disagrees with the
  # clients that reach or use it is in no row, and the task fails, naming the table.
  def test_the_client_application_rows_sum_to_the_registered_total
    I::ENGINES.each do |e|
      table = I.client_table(rows, e)
      assert_equal 5592, table.values.sum { |c| c["only"] }, "#{e}: the rows do not sum to the registered total"
      I.tally_dispositions(rows, e).each { |d, n| assert_equal n, table.values.sum { |c| c[d] }, "#{e}: the #{d} column" }
    end
    iris = I.client_table(rows, "iris")
    assert_equal({ "may" => 1648, "only" => 1626, "proven" => 0, "excluded" => 0, "unreachable" => 60, "unaccounted" => 1566 }, iris["CRS GUI"])
    # lakeraven-ehr calls 21 of the RPCs only the Registration GUI's option reaches, and BPRM one of them.
    assert_equal [ 101, 80 ], iris["Patient Registration GUI"].values_at("may", "only")
    md = files["rpc-inventory.md"]
    assert_includes md, "| CRS GUI | 1648 | 1626 | 0 | 0 | 60 | 1566 |"
    assert_includes md, "| registered (the sum) | | 5592 | 45 | 75 | 604 | 4868 |"

    unmarked = rows.map(&:dup)
    unmarked.find { |r| r["rpc"] == "BGPG 06 ALL REPORT" }["app_specific"] = ""
    assert_equal [ "the iris client application table counts 5591 RPCs, not the 5592 it registers",
                   "the ydb client application table counts 5591 RPCs, not the 5592 it registers" ], I.problems(unmarked, releases, I.context_clients(ROOT))
  end

  # An RPC lakeraven-ehr calls is never excluded: excluding one fails the inventory, naming it.
  def test_an_rpc_lakeraven_ehr_calls_cannot_be_excluded
    assert_equal "yes", row("XUS GET USER INFO")["lakeraven_ehr"]
    excluded = I.reviewed_exclusions(ROOT).merge("XUS GET USER INFO" => "write_needs_fixture")
    rs = I.rows(releases, coverage, I.clients(ROOT), excluded)
    assert_equal [ "XUS GET USER INFO is excluded (write_needs_fixture) and lakeraven-ehr calls it: " \
                   "take it out of #{I::EXCLUSIONS} and prove it" ], I.problems(rs, releases, I.context_clients(ROOT))
    assert_equal %w[excluded excluded], rs.find { |r| r["rpc"] == "XUS GET USER INFO" }.values_at("disposition_iris", "disposition_ydb")
  end

  # ADR 0004's legacy tier (data/rpc_tiers/legacy.txt) is a reviewed exclusion, legacy_tier, for each RPC in it
  # that no wrapper sends; exclusions.yml's own reason wins where it names one too, and a legacy RPC a wrapper
  # sends is proven like any other (rpms-rpc#957).
  def test_a_legacy_tier_rpc_no_wrapper_sends_is_excluded
    assert_equal %w[legacy_tier excluded excluded], row("ORWDX DGNM").values_at("excluded", "disposition_iris", "disposition_ydb")
    assert_equal "gui_plumbing", row("ORWCH SAVESIZ")["excluded"], "exclusions.yml names it too"
    getboil = row("TIU TEMPLATE GETBOIL")
    assert_equal "", getboil["excluded"]
    assert_includes getboil["wrappers"], "NoteTemplate.boilerplate"
    refute I.reviewed_exclusions(ROOT).key?("TIU TEMPLATE GETBOIL")
    assert_equal "legacy_tier", RpcCoverage.legacy_tier_exclusions(ROOT, sent: {})["TIU TEMPLATE GETBOIL"], "in the tier, kept out only because a wrapper sends it"
  end

  # A legacy-tier RPC lakeraven-ehr calls fails the inventory, naming the tier file to take it out of.
  def test_a_legacy_tier_rpc_lakeraven_ehr_calls_fails_the_inventory
    excluded = I.reviewed_exclusions(ROOT).merge("XUS GET USER INFO" => "legacy_tier")
    rs = I.rows(releases, coverage, I.clients(ROOT), excluded)
    assert_equal [ "XUS GET USER INFO is excluded (legacy_tier) and lakeraven-ehr calls it: " \
                   "take it out of the legacy tier (data/rpc_tiers/legacy.txt) and prove it" ], I.problems(rs, releases, I.context_clients(ROOT))
  end

  # A reviewed exclusion on an RPC a wrapper sends stays in the row and is named in the summary.
  def test_an_excluded_rpc_a_wrapper_sends_is_reported
    excluded = I.reviewed_exclusions(ROOT).merge("ORWU USERINFO" => "gui_plumbing")
    rs = I.rows(releases, coverage, I.clients(ROOT), excluded)
    r = rs.find { |x| x["rpc"] == "ORWU USERINFO" }
    assert_equal "gui_plumbing", r["excluded"]
    refute_empty r["wrappers"]
    assert_equal [ [ "BEHOCIR1 GETCCDS", "callee_not_public" ], [ "ORWU USERINFO", "gui_plumbing" ] ], I.summary(rs, releases)[:excluded_wrapped]
  end

  # The header the inventory had before excluded and the VueCentric counts (rpms-rpc efa4ba23).
  HEADER_EFA4BA23 = "rpc,package_prefix,package,registered_iris,registered_ydb,reach_iris,reach_ydb,contexts,entry_point," \
                    "vuecentric,bprm,lakeraven_ehr,wrappers,wrapper_paths,rpc_path,resource,operation,operation_source,read_write," \
                    "live_tests,captured_replies,live_iris,live_ydb,wire_cases_iris,wire_cases_ydb\n"

  def test_release_notes_name_both_tags_and_the_column_change
    header = files["rpc-inventory.csv"].lines.first
    tags = { "iris" => IRIS, "ydb" => YDB }
    notes = I.release_notes(tags, header, { tag: "v0.4.0", header: HEADER_EFA4BA23 })
    assert_includes notes, "`bundle exec rake rpc:inventory IRIS=#{IRIS} YDB=#{YDB}`"
    assert_includes notes, "Columns changed since `v0.4.0`: added `clients`, `client_scope`, `app_specific`, `vuecentric_calls`, `vuecentric_sessions`, " \
                           "`excluded`, `disposition_iris`, `disposition_ydb`; removed or renamed none."
    assert_includes I.release_notes(tags, header, { tag: "v0.5.0", header: header }), "Columns: the same #{I::COLUMNS.size} as `v0.5.0`."
    assert_includes I.release_notes(tags, header, nil), "the first release to carry the inventory"
  end

  # A re-run replaces the section; the rest of the release's notes stay as written.
  def test_the_notes_section_is_replaced_not_repeated
    tags = { "iris" => IRIS, "ydb" => YDB }
    first = I.splice_notes("**Added:** a thing.\n", I.release_notes(tags, HEADER_EFA4BA23, nil))
    header = files["rpc-inventory.csv"].lines.first
    again = I.splice_notes(first, I.release_notes(tags, header, nil))
    assert again.start_with?("**Added:** a thing.\n\n#{I::NOTES_BEGIN}")
    assert_equal 1, again.scan(I::NOTES_BEGIN).size
    assert_includes again, "Columns (#{I::COLUMNS.size};"
  end

  def test_the_previous_release_is_the_newest_published_one_before_with_the_csv
    csv = [ { "name" => "rpc-inventory.csv" } ]
    list = [
      { "tag_name" => "v0.6.0", "draft" => false, "prerelease" => false, "published_at" => "2026-12-01T00:00:00Z", "assets" => [] },
      { "tag_name" => "v0.5.1", "draft" => true, "prerelease" => false, "published_at" => nil, "assets" => csv },
      { "tag_name" => "v0.5.0", "draft" => false, "prerelease" => false, "published_at" => "2026-11-25T00:00:00Z", "assets" => csv },
      { "tag_name" => "v0.4.0", "draft" => false, "prerelease" => false, "published_at" => "2026-10-12T19:37:34Z",
        "assets" => [ { "name" => "client-api.openapi.json" } ] }
    ]
    assert_equal "v0.5.0", I.previous_release(list, "v0.6.0")
    assert_nil I.previous_release(list, "v0.5.0")
  end

  def test_the_newest_published_release_per_engine_is_the_default
    list = [
      { "tag_name" => "#{YDB}x", "draft" => false, "prerelease" => false, "published_at" => "2026-11-20T00:00:00Z", "assets" => [] },
      { "tag_name" => "bcer-9.0-20261118-d4547cf-ydb", "draft" => true, "prerelease" => false, "published_at" => nil,
        "assets" => [ { "name" => "bcer-9.0-20261118-d4547cf-ydb-rpcs.json" } ] },
      { "tag_name" => YDB, "draft" => false, "prerelease" => false, "published_at" => "2026-11-16T03:59:25Z",
        "assets" => [ { "name" => "#{YDB}-rpcs.json" } ] },
      { "tag_name" => IRIS, "draft" => false, "prerelease" => false, "published_at" => "2026-11-16T05:57:15Z",
        "assets" => [ { "name" => "#{IRIS}-rpcs.json" } ] },
      { "tag_name" => "bcer-9.0-20261113-3f5487a-iris", "draft" => false, "prerelease" => false,
        "published_at" => "2026-11-15T18:44:55Z", "assets" => [ { "name" => "bcer-9.0-20261113-3f5487a-iris-rpcs.json" } ] }
    ]
    assert_equal({ "iris" => IRIS, "ydb" => YDB }, I.latest_tags(list))
  end

  def test_operations_from_an_rpc_name
    assert_equal "list", I.name_operation("ORQQAL LIST")
    assert_equal "get", I.name_operation("DDR GETS ENTRY DATA")
    assert_equal "create", I.name_operation("BSDX ADD NEW APPOINTMENT")
    assert_equal "delete", I.name_operation("BGOVDLV DEL")
    assert_nil I.name_operation("DDR FILER")
  end
end
