# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"
require "fileutils"
require_relative "../../tools/scenario_plan"

# tools/scenario_plan.rb on this checkout's live specs (rpms-rpc#974): the rows their `proves` declarations make
# of openrpms-ux's test plan, and the check that goes red when that plan is stale or a spec declares a scenario
# openrpms-ux does not have. openrpms-ux is a private repository and no part of this suite, so the check runs on
# a directory laid out as its checkout is: the plan file the rake task writes, and a STORIES.md that names the
# scenarios the specs declare (minus one, to stand for a scenario renamed or retired there).
class ScenarioPlanTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  P = ScenarioPlan

  def setup
    @ux = Dir.mktmpdir("openrpms-ux")
    FileUtils.mkdir_p(File.join(@ux, File.dirname(P::PLAN)))
  end

  def teardown = FileUtils.rm_rf(@ux)

  def rows = (@rows ||= P.rows(ROOT))
  def declared = rows.map(&:first).uniq
  def of(example) = rows.select { |row| row[7] == example }
  def stories(ids) = File.write(File.join(@ux, P::STORIES), ids.map { |id| "- **#{id}** Given ...\n" }.join)
  def plan = File.join(@ux, P::PLAN)

  def rake(task)
    Open3.capture2e({ "OPENRPMS_UX" => @ux }, Gem.ruby, "-S", "rake", "-f", File.join(ROOT, "Rakefile"), task, chdir: ROOT)
  end

  # The line a row's spec column points at.
  def line_at(spec)
    file, line = spec.split(":")
    File.readlines(File.join(ROOT, file))[line.to_i - 1]
  end

  def test_the_terminology_spec_proves_part_of_the_diagnosis_search_as_the_provider_and_the_clerk
    got = of("TerminologyLiveTest#test_search_then_detail_then_code_sets")

    assert_equal [ [ "S-VIS-02.4", "partial", "rpc", "written", "PROFILE,MD", "rpms-rpc" ],
                   [ "S-VIS-02.4", "partial", "rpc", "written", "PROFILE,REG", "rpms-rpc" ] ], got.map { |row| row.first(6) }
    assert(got.all? { |row| line_at(row[6]).include?("def test_search_then_detail_then_code_sets") }, got.inspect)
  end

  def test_the_forecast_spec_proves_the_whole_then_of_a_forecast_not_made_as_the_provider
    got = of("ImmunizationForecastLiveTest#test_the_demo_build_says_forecasting_is_disabled")

    assert_equal [ [ "S-VIS-11.2", "full", "rpc", "written", "PROFILE,MD", "rpms-rpc" ] ], got.map { |row| row.first(6) }
    assert_includes line_at(got.first[6]), "def test_the_demo_build_says_forecasting_is_disabled"
  end

  # A file of several spec classes: each class's scenarios run only as its own roles, and a class that declares
  # none makes no row, though another class in its file does.
  def test_each_spec_class_declares_for_itself
    booking = of("PilotBookAppointmentLiveTest#test_a_booked_slot_shows_on_the_clinic_schedule_and_in_the_patients_appointments")
    undo = of("PilotUndoCheckinLiveTest#test_undoing_a_check_in_clears_it_and_the_appointment_is_scheduled_again")

    assert_equal [ [ "S-SCH-01.1", "PROFILE,SCHED" ] ], booking.map { |row| row.values_at(0, 4) }
    assert_equal [ [ "S-SCH-03.9", "PROFILE,REG" ] ], undo.map { |row| row.values_at(0, 4) }
    assert_empty of("CoverSheetSignatureCodeLiveTest#test_has_an_electronic_signature_code_as_the_row_says")
  end

  def test_write_then_check_is_explicit_success
    stories(declared)

    out, status = rake("test:scenario_plan:write")
    assert status.success?, out
    assert_match(/EXPLICIT SUCCESS: wrote .*rpms-rpc\.tsv: #{rows.size} rows/, out)
    assert_equal P.tsv(rows), File.read(plan)

    out, status = rake("test:scenario_plan:check")
    assert status.success?, out
    assert_match(/EXPLICIT SUCCESS: .*rpms-rpc\.tsv is what the live specs declare/, out)
  end

  def test_the_check_fails_on_a_stale_plan
    stories(declared)
    File.write(plan, P.tsv(rows.drop(1)))

    assert_equal [ "#{P::PLAN} is not what the live specs declare: run rake test:scenario_plan:write" ], P.problems(ROOT, @ux)
  end

  def test_the_check_fails_on_a_scenario_openrpms_ux_no_longer_has
    stories(declared - [ "S-VIS-11.2" ])
    File.write(plan, P.tsv(rows))

    assert_equal [ "a live spec declares S-VIS-11.2, which is not a scenario in #{P::STORIES}" ], P.problems(ROOT, @ux)
  end
end
