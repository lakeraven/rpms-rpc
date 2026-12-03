# frozen_string_literal: true

require_relative "live_helper"
require "rpms_rpc/api/ddr_fileman"
require "rpms_rpc/api/problem"

# Problem.edit_load reads ORQQPL EDIT LOAD (EDLOAD^ORQQPL1): the problem's
# fields for an edit, as GETFLDS^GMPLEDT3 reads them, in two sets, :new and
# :original, the same at load. The spec loads a problem the build seeds in
# PROBLEM (#9000011), on its own patient's list, and reads each field back
# through DDR GETS ENTRY DATA. That edit_load reads only the patient's own
# problems is problem_detail_live_test.rb's (rpms-rpc#919). This spec reads
# only; it files nothing.
class ProblemEditLoadLiveTest < LiveSpec::Test
  runs_as :provider

  PROBLEM_FILE = "9000011"
  # The fields edit_load types from an internal value DDR also answers, with
  # the attribute each is read into.
  READ_BACK = { ".01" => :diagnosis, ".05" => :provider_narrative, ".12" => :status, "1.05" => :responsible_provider,
                "1.14" => :priority }.freeze

  def test_edit_load_reads_a_seeded_problems_fields
    ien, dfn, institution = first_problem
    filed = filed_fields(ien)

    loaded = RpmsRpc::Problem.edit_load(dfn, ien, provider_duz: client.duz, institution_ien: institution)

    refute_nil loaded, "Problem.edit_load(#{dfn}, #{ien}) answered nil"
    refute loaded.key?(:altered), "the $C(254) delimiters alter no value: #{loaded.inspect}"
    assert_equal loaded[:new], loaded[:original], "NEW and ORG are the same values at load"
    fields = loaded[:new]
    assert_equal RpmsRpc::Mappings::PROBLEM_EDIT_LOAD_FIELDS.values.map(&:first) + [ :notes ], fields.keys
    READ_BACK.each do |field, name|
      internal, external = filed.dig(field, :internal).to_s, filed.dig(field, :external).to_s
      value = fields[name]
      if internal.empty?
        assert_nil value, "#{name} (#{field}) is empty on file"
      elsif value.key?(:ien)
        assert_equal({ ien: internal.to_i, name: external }, value, "#{name} (#{field})")
      else
        assert_equal({ code: internal, name: external }, value, "#{name} (#{field})")
      end
    end
    { ".08" => :date_entered, ".13" => :date_of_onset }.each do |field, name|
      assert_equal RpmsRpc::FilemanDateParser.parse_date(filed.dig(field, :internal)), fields[name], "#{name} (#{field})"
    end
    assert_equal RpmsRpc::FilemanDateParser.parse_datetime_or_date(filed.dig(".03", :internal)), fields[:date_last_modified]
    refute_nil fields[:diagnosis], "a seeded problem has a DIAGNOSIS"
    assert_kind_of Array, fields[:notes]
  end

  private

  # [[IEN, DFN, LOCATION]] of every problem in #9000011. LOCATION (.06) is
  # the facility the problem is numbered under, an INSTITUTION IEN.
  def problems
    @problems ||= begin
      listed = RpmsRpc::DdrFileman.lister(file: PROBLEM_FILE, fields: "@;.02;.06", flags: "IP")
      flunk "DDR LISTER on PROBLEM (#{PROBLEM_FILE}) gave no reply" if listed.nil? || listed[:error]

      listed[:entries].map { |e| [ e[:ien], e[:pieces][0].to_s, e[:pieces][1].to_s ] }
    end
  end

  # The first problem on its own patient's list (ORQQPL LIST, every status).
  def first_problem
    problems.find { |ien, dfn, _| listed?(dfn, ien) } || flunk("no patient lists a problem of PROBLEM (#{PROBLEM_FILE}) on this build")
  end

  def listed?(dfn, ien) = RpmsRpc::Problem.for_patient(dfn).any? { |row| row[:ien].to_s == ien.to_s }

  # The problem's fields as DDR GETS ENTRY DATA answers them, internal and external.
  def filed_fields(ien)
    entry = RpmsRpc::DdrFileman.gets_entry(file: PROBLEM_FILE, iens: "#{ien},", fields: ".01;.03;.05;.08;.12;.13;1.05;1.14", flags: "IE")
    flunk "DDR GETS on PROBLEM #{ien} answered #{entry.inspect}" if entry.nil? || entry[:error] || entry[:malformed]

    entry[:fields]
  end
end
