# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"

Dir[File.expand_path("../../lib/rpms_rpc/api/**/*.rb", __dir__)].each { |file| require file }

# docs/PATIENT_BINDING.md lists every finder that reads a patient's record by
# its id, with the read it binds the id to the patient through (rpms-rpc#919).
# A GET shape whose path names a patient record's id has a row, and every row
# names a public method the gem has.
class PatientBindingTest < Minitest::Test
  DOC = File.expand_path("../../docs/PATIENT_BINDING.md", __dir__)
  RECORD_IDS = %w[visit_ien note_ien consult_ien order_ien measurement_ien medication_id
                  record_ien form_ien plan_ien case_ien group_ien intake_ien].freeze
  # Where a path says {ien}, these resources name a patient's record by it.
  RECORD_RESOURCES = %w[problems immunizations referrals].freeze

  def rows
    @rows ||= File.readlines(DOC).filter_map do |line|
      finder, binding = line.match(/\A\| `([^`]+)` \| (.+?) \|\s*\z/)&.captures
      [ "RpmsRpc::#{finder}", binding ] if finder
    end.to_h
  end

  def record_reads
    RpmsRpc::Shape.all.filter_map do |(mod, method), shape|
      next unless shape[:verb] == "GET"

      ids = shape[:path].scan(/\{(\w+)\}/).flatten
      next unless ids.intersect?(RECORD_IDS) || (ids.include?("ien") && RECORD_RESOURCES.include?(shape[:resource]))

      "#{mod.name}.#{method}"
    end
  end

  def test_every_read_of_a_record_by_its_id_states_its_binding
    missing = record_reads - rows.keys
    assert_empty missing, "add a row to docs/PATIENT_BINDING.md for each: #{missing.sort.join(', ')}"
  end

  def test_every_row_names_a_finder_the_gem_has
    unknown = rows.keys.reject do |name|
      mod, method = name.split(/\.(?=[^.]+\z)/)
      Object.const_defined?(mod) && Object.const_get(mod).respond_to?(method)
    end
    assert_empty unknown, "docs/PATIENT_BINDING.md names finders the gem does not have"
  end
end
