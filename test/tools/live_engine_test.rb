# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "open3"

# bin/live_engine runs the live specs once per test role on one engine. Its YottaDB path is proven by running it
# (rake live:ydb, and the release workflow's live jobs). These runs prove its IRIS path, which needs a running IRIS
# container: docker and bundle are stubs on PATH that record what they were asked, so nothing touches Docker or a
# broker. The docker stub answers for one running container, rpms-iris, the way openrpms' fresh-up-iris publishes it.
class LiveEngineTest < Minitest::Test
  SCRIPT = File.expand_path("../../bin/live_engine", __dir__)

  def setup
    @tmp = Dir.mktmpdir("live-engine")
    @bin = File.join(@tmp, "bin")
    @summaries = File.join(@tmp, "summaries")
    FileUtils.mkdir_p(@bin)
    stub("docker", <<~SH)
      echo "$*" >> #{@tmp}/docker.calls
      [ "$1 $2" = "container inspect" ] && [ "$5" = rpms-iris ] && case "$4" in
        *State.Running*) echo true; exit 0 ;;
        *Config.Image*) echo iris-engine:2025.1; exit 0 ;;
        *org.openrpms.standup*) echo "${STUB_STANDUP-iris}"; exit 0 ;;
      esac
      [ "$1 $2 $3" = "port rpms-iris 9200/tcp" ] && { echo 127.0.0.1:61200; exit 0; }
      [ "$1 $2 $3" = "port rpms-iris 9101/tcp" ] && { echo 127.0.0.1:61101; exit 0; }
      echo "Error: No such container" >&2
      exit 1
    SH
    # Records the live run's settings and writes the summary rake test:live would, failing as STUB_FAIL_ROLE.
    stub("bundle", <<~SH)
      echo "$ROLE|$BROKER_HOST|$BROKER_PORT|$BMX_PORT|${LIVE_DISPOSABLE:-}|$LIVE_SUMMARY_DIR|${LIVE_BUILD:-}|$*" >> #{@tmp}/bundle.calls
      fail=0; [ "$ROLE" = "${STUB_FAIL_ROLE:-}" ] && fail=1
      echo "{\\"role\\":\\"$ROLE\\",\\"runs\\":7,\\"failures\\":$fail,\\"errors\\":0,\\"skips\\":1}" > "$LIVE_SUMMARY_DIR/$ROLE.json"
      exit $fail
    SH
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  def stub(name, body)
    path = File.join(@bin, name)
    File.write(path, "#!/usr/bin/env bash\n#{body}")
    File.chmod(0o755, path)
  end

  def run_engine(*args, env: {})
    base = { "PATH" => "#{@bin}:#{ENV.fetch('PATH')}", "LIVE_SUMMARY_DIR" => @summaries, "LIVE_DISPOSABLE" => nil,
             "LIVE_BUILD" => nil, "BROKER_PROTOCOL" => nil, "GITHUB_ACTIONS" => nil, "GITHUB_STEP_SUMMARY" => nil }
    out, status = Open3.capture2e(base.merge(env), SCRIPT, *args)
    [ out, status ]
  end

  def calls(name)
    path = File.join(@tmp, "#{name}.calls")
    File.exist?(path) ? File.readlines(path, chomp: true) : []
  end

  def test_iris_runs_each_role_on_the_named_containers_cia_and_bmx_ports_and_never_starts_or_removes_it
    out, status = run_engine("iris", "rpms-iris", "provider", "scheduler")

    assert status.success?, out
    iris = File.join(@summaries, "iris")
    assert_equal [ "provider|127.0.0.1|61200|61101||#{iris}|rpms-iris on iris-engine:2025.1|exec rake test:live",
                   "scheduler|127.0.0.1|61200|61101||#{iris}|rpms-iris on iris-engine:2025.1|exec rake test:live" ],
                 calls("bundle")
    assert_empty calls("docker").grep(/\A(run|rm|stop|restart|start|kill)\b/)
    assert_match(/provider\s+passed\s+7\s+0\s+0\s+1/, out)
    assert_match(/EXPLICIT SUCCESS: every role's live specs passed on iris \(rpms-iris on iris-engine:2025.1\)/, out)
  end

  # IRIS has one database for every role, so the run declares nothing disposable; the caller does.
  def test_iris_passes_on_the_callers_disposable_declaration_and_build
    out, status = run_engine("iris", "rpms-iris", "front_desk_clerk",
                             env: { "LIVE_DISPOSABLE" => "1", "LIVE_BUILD" => "bcer-9.0-20261116-2a9b3fe-iris" })

    assert status.success?, out
    assert_equal [ "front_desk_clerk|127.0.0.1|61200|61101|1|#{File.join(@summaries, 'iris')}|bcer-9.0-20261116-2a9b3fe-iris|exec rake test:live" ],
                 calls("bundle")
  end

  def test_iris_refuses_a_container_that_is_not_running
    out, status = run_engine("iris", "rpms-iris-gone", "provider")

    refute status.success?
    assert_match(/no running container named rpms-iris-gone \(openrpms stands one up: make fresh-up-iris/, out)
    assert_empty calls("bundle")
  end

  def test_a_failing_role_fails_the_run_after_every_role_has_run
    out, status = run_engine("iris", "rpms-iris", "provider", "scheduler", env: { "STUB_FAIL_ROLE" => "provider" })

    refute status.success?
    assert_equal %w[provider scheduler], calls("bundle").map { |line| line.split("|").first }
    assert_match(/provider\s+failed\s+7\s+1\s+0\s+1/, out)
    assert_match(/scheduler\s+passed\s+7\s+0\s+0\s+1/, out)
    assert_match(/FAILED on iris: provider/, out)
  end

  def test_the_operator_runs_only_on_a_container_openrpms_standup_made
    out, status = run_engine("iris", "rpms-iris", "operator", "provider", env: { "STUB_STANDUP" => "" })

    refute status.success?
    assert_match(/operator refused/, out)
    assert_equal %w[provider], calls("bundle").map { |line| line.split("|").first }
  end
end
