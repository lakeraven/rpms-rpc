# frozen_string_literal: true

# This repo's rows of the openrpms-ux test plan, from the live specs' `proves` declarations (rpms-rpc#974):
# docs/product-cycle/tests/rpms-rpc.tsv in an openrpms-ux checkout, which OPENRPMS_UX names. The implementation
# is tools/scenario_plan.rb, which is not part of the gem.
#
#   rake test:scenario_plan                                print the rows
#   rake test:scenario_plan:write OPENRPMS_UX=<checkout>   write them into that checkout
#   rake test:scenario_plan:check OPENRPMS_UX=<checkout>   exit 1 when that checkout's file is not what the specs
#                                                          declare, or a spec declares a scenario its STORIES.md
#                                                          does not have
namespace :test do
  plan_root = File.expand_path("../..", __dir__)
  plan_ux = lambda do |task|
    ux = File.expand_path(ENV["OPENRPMS_UX"].to_s)
    unless File.file?(File.join(ux, "docs/product-cycle/STORIES.md"))
      abort "rake test:scenario_plan:#{task}: OPENRPMS_UX=<an openrpms-ux checkout> is required " \
            "(#{ux} has no docs/product-cycle/STORIES.md)"
    end
    require File.join(plan_root, "tools/scenario_plan")
    ux
  end

  desc "Print the openrpms-ux test plan rows the live specs' proves declarations make"
  task :scenario_plan do
    require File.join(plan_root, "tools/scenario_plan")
    print ScenarioPlan.tsv(ScenarioPlan.rows(plan_root))
  end

  namespace :scenario_plan do
    desc "Write docs/product-cycle/tests/rpms-rpc.tsv into the openrpms-ux checkout OPENRPMS_UX names"
    task :write do
      ux = plan_ux.call("write")
      rows = ScenarioPlan.rows(plan_root)
      path = File.join(ux, ScenarioPlan::PLAN)
      File.write(path, ScenarioPlan.tsv(rows))
      puts "EXPLICIT SUCCESS: wrote #{path}: #{rows.size} rows"
    end

    desc "Exit 1 when OPENRPMS_UX's rpms-rpc.tsv is stale, or a live spec declares a scenario its STORIES.md does not have"
    task :check do
      ux = plan_ux.call("check")
      problems = ScenarioPlan.problems(plan_root, ux)
      problems.each { |problem| warn "EXPLICIT FAILURE: #{problem}" }
      abort "rake test:scenario_plan:check failed (#{problems.size})" unless problems.empty?
      puts "EXPLICIT SUCCESS: #{File.join(ux, ScenarioPlan::PLAN)} is what the live specs declare"
    end
  end
end
