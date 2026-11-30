# frozen_string_literal: true

# The live specs on each engine, every test role in turn, through bin/live_engine: the script the openrpms release
# workflow's live jobs run, so a workstation and CI run the same commands (README, Testing). Roles default to every
# role a live spec declares; name some in the brackets.
#
#   rake live:ydb                        a fresh container per role of the recorded release (IMAGE=<ref> for another)
#   rake "live:ydb[provider,scheduler]"  only those roles
#   rake "live:iris[rpms-iris]"          a running IRIS container (openrpms: make fresh-up-iris), every role in turn
#   rake "live:both[rpms-iris]"          live:ydb, then live:iris; fails when either does
#
# Summaries: coverage/live/ydb/<role>.json and coverage/live/iris/<role>.json (under LIVE_SUMMARY_DIR when set).
namespace :live do
  script = File.expand_path("../../bin/live_engine", __dir__)

  desc "Run the live specs on YottaDB: each role on a fresh container of IMAGE (default the recorded release)"
  task :ydb do |_t, args|
    sh script, "ydb", *args.extras
  end

  desc "Run the live specs on IRIS: each role in turn on the running IRIS container named in the brackets"
  task :iris, [ :container ] do |_t, args|
    sh script, "iris", args[:container].to_s, *args.extras
  end

  desc "Run live:ydb, then live:iris on the running IRIS container named in the brackets"
  task :both, [ :container ] do |_t, args|
    abort "live:both: name the running IRIS container: rake \"live:both[rpms-iris]\"" if args[:container].to_s.empty?

    failed = { "ydb" => [], "iris" => [ args[:container] ] }.reject do |engine, target|
      system(script, engine, *target, *args.extras)
    end.keys
    abort "live:both: failed on #{failed.join(' and ')}" unless failed.empty?
    puts "live:both: every role's live specs passed on ydb and iris"
  end
end
