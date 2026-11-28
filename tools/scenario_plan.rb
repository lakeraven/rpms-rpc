# frozen_string_literal: true

require_relative "../test/live/live_env"

# This repo's rows of the openrpms-ux test plan: docs/product-cycle/tests/rpms-rpc.tsv in an openrpms-ux
# checkout (openrpms-ux docs/product-cycle/IMPLEMENTATIONS.md, "Producers"; rpms-rpc#974).
#
# A live spec declares the scenarios it proves beside its role (`proves "S-VIS-02.4"`, test/live/live_helper.rb).
# Each declaration makes one row for each test of that spec and each role it runs as. The rows are read from the
# specs' source, as `rake test:live_roles` reads their roles, so no spec is loaded and the plan cannot drift from
# the declarations. A declaration or test belongs to the `class ... < LiveSpec::Test` above it, and a later
# `runs_as` or `proves` replaces an earlier one, as it does when the class loads.
#
#   scenario   the id the spec declares
#   proves     full when the declaration says the spec asserts the scenario's whole Then
#              (`proves "S-VIS-11.2", whole_then: true`), else partial
#   interface  rpc
#   state      written
#   as         the RPMS account of the role (RpmsRpc::TestRoles)
#   repo       rpms-rpc
#   spec       the test's file and line
#   example    Class#test, as a live run's summary names the spec
#
# Lives under tools/ so it never ships in the gem.
module ScenarioPlan
  COLUMNS = %w[scenario proves interface state as repo spec example].freeze
  PLAN = "docs/product-cycle/tests/rpms-rpc.tsv"
  STORIES = "docs/product-cycle/STORIES.md"
  SPEC = /\Aclass (\w+) < LiveSpec::Test\b/

  module_function

  # One row per scenario a live spec declares, for each of its tests and each role it runs as.
  def rows(root)
    LiveSpec::SPEC_GLOBS.values.flat_map { |glob| Dir[File.join(root, glob)] }.sort.flat_map do |path|
      specs(path, path.delete_prefix("#{root}/")).flat_map do |spec|
        spec[:scenarios].product(spec[:tests], spec[:roles]).map do |id, (test, line), role|
          [ id, spec[:whole_then] ? "full" : "partial", "rpc", "written", LiveSpec::ROLES.fetch(role).account,
            "rpms-rpc", "#{spec[:file]}:#{line}", "#{spec[:name]}##{test}" ]
        end
      end
    end
  end

  # The spec classes of one file: each one's name, roles, scenarios, whole_then and [test, line] pairs.
  def specs(path, file)
    File.foreach(path).with_index(1).each_with_object([]) do |(text, line), found|
      if (name = text[SPEC, 1])
        found << { name: name, file: file, roles: [], scenarios: [], whole_then: false, tests: [] }
      elsif (args = text[/\A\s*runs_as\s+(.+)$/, 1])
        found.last[:roles] = args.scan(/:([a-z_]+)/).flatten.map(&:to_sym)
      elsif (args = text[/\A\s*proves\s+(.+)$/, 1])
        found.last[:scenarios] = args.scan(/"([^"]*)"/).flatten
        found.last[:whole_then] = args.match?(/\bwhole_then:\s*true\b/)
      elsif (test = text[/\A\s*def (test_\w+)/, 1])
        found.last[:tests] << [ test, line ]
      end
    end
  end

  def tsv(rows) = ([ COLUMNS ] + rows).map { |row| row.join("\t") }.join("\n") + "\n"

  # Why the plan file in the openrpms-ux checkout UX is not what the live specs say, or [] when it is:
  # each declared scenario its STORIES.md does not have (renamed or retired), and a stale or missing file.
  def problems(root, ux)
    rows = rows(root)
    known = File.read(File.join(ux, STORIES)).scan(/\*\*(S-[A-Z]+-\d+\.\d+)\*\*/).flatten
    plan = File.join(ux, PLAN)
    found = (rows.map(&:first).uniq - known).map { |id| "a live spec declares #{id}, which is not a scenario in #{STORIES}" }
    found << "#{PLAN} is not what the live specs declare: run rake test:scenario_plan:write" unless File.file?(plan) && File.read(plan) == tsv(rows)
    found
  end
end
