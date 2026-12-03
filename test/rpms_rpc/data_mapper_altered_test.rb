# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require_relative "captured_replies"

# DataMapper carries a reply's altered flag to hosts (rpms-rpc#478). A row read from a line that had a byte
# replaced to become valid UTF-8 says `altered: true`; a String value read from such a reply is a Reply::Text
# that answers altered?. A clean row has no :altered key and a clean value is a plain String, so every shape a
# host already reads holds. The identity readers (Patient.search, Patient.find, Practitioner.find and .search)
# return DataMapper's rows as they come, so their rows carry it.
#
# Every reply is a capture (test/fixtures/captured_replies/), replayed through CiaClient's own reply grammar.
# One arrives with a byte that is not UTF-8 as RPMS sent it: ORQQPL EDIT LOAD separates its pieces with $C(254),
# the byte 0xFE, and Problem.edit_load reads the replaced byte as that delimiter, so only a value can be altered.
# No captured reply of the identity readers holds such a byte, because the demo data is ASCII. So
# those tests take the capture and put one Latin-1 byte into a name, the way a stored Latin-1 name arrives: a
# live read of a stored 0xB7 comes over every broker as that one byte (test/fixtures/wire_charset/).
class RpmsRpc::DataMapperAlteredTest < Minitest::Test
  REPLACED = RpmsRpc::Reply::REPLACEMENT

  def teardown = RpmsRpc.reset!

  def replay(script)
    client = CapturedReplies::ReplayCiaClient.new(script)
    RpmsRpc.configure { |cfg| cfg.client = client }
    client
  end

  def capture(slug, name) = CapturedReplies.raw(slug, name)

  # The capture with the second byte of +text+ replaced by 0xC9, Latin-1 for E-acute.
  def latin1(slug, name, text)
    raw = capture(slug, name)
    assert_includes raw, text.b, "#{slug} #{name} holds #{text}"
    raw.sub(text.b, text.b.dup.tap { |t| t.setbyte(1, 0xC9) })
  end

  def altered?(value) = RpmsRpc::Reply.altered?(value)

  # -- a reply RPMS sends with a byte that is not UTF-8

  # Its $C(254) delimiters arrive replaced, every line of it, and Problem.edit_load splits on them, so they
  # alter no value: the result has no :altered key.
  def test_a_delimiter_that_is_not_utf8_alters_no_value
    replay("ORQQPL LIST" => [ capture("problem-edit-load", "edit_load_seed/1") ],
           "ORQQPL EDIT LOAD" => [ capture("problem-edit-load", "edit_load_seed/2") ])

    loaded = RpmsRpc::Problem.edit_load(99_902, 1, provider_duz: 206, institution_ien: 7819)

    refute loaded.key?(:altered), loaded.inspect
    assert_equal "*TYPE 2 DIABETES MELLITUS", loaded[:new][:provider_narrative][:name]
  end

  # A value that had a byte replaced makes the result altered.
  def test_a_value_that_is_not_utf8_reads_as_altered
    replay("ORQQPL LIST" => [ capture("problem-edit-load", "edit_load_seed/1") ],
           "ORQQPL EDIT LOAD" => [ latin1("problem-edit-load", "edit_load_seed/2", "DEMO,DOCTOR") ])

    loaded = RpmsRpc::Problem.edit_load(99_902, 1, provider_duz: 206, institution_ien: 7819)

    assert_equal true, loaded[:altered]
    assert_equal "D#{REPLACED}MO,DOCTOR", loaded[:new][:responsible_provider][:name]
  end

  # -- the identity readers

  def test_patient_search_flags_the_row_whose_name_was_altered_and_no_other
    replay("ORWPT LIST ALL" => [ latin1("data-mapper-fetch", "list_from_demo/1", "DRIFT,SAM") ])

    rows = RpmsRpc::Patient.search("DEMO")
    altered, clean = rows.partition { |row| row[:dfn] == 990_030 }

    assert_equal [ { dfn: 990_030, name: "D#{REPLACED}IFT,SAM", altered: true } ], altered
    refute_empty clean
    assert(clean.none? { |row| row.key?(:altered) }, clean.inspect)
  end

  def test_patient_find_is_altered_when_either_read_was_and_unchanged_when_neither_was
    replay("ORWPT SELECT" => [ capture("data-mapper-fetch", "select/1") ] * 2,
           "ORWPT ID INFO" => [ latin1("orwpt-id-info", "blank_ssn", "USER,TEST"), capture("orwpt-id-info", "blank_ssn") ])

    altered = RpmsRpc::Patient.find(2)
    clean = RpmsRpc::Patient.find(2)

    assert_equal true, altered[:altered]
    assert_equal "U#{REPLACED}ER,TEST", altered[:name]
    assert_equal altered.except(:altered, :name), clean.except(:name)
    refute clean.key?(:altered), clean.inspect
  end

  def test_practitioner_find_is_altered_when_the_user_info_was
    replay("ORWU USERINFO" => [ latin1("user-management", "userinfo", "MANAGER,SYSTEM") ])

    found = RpmsRpc::Practitioner.find(4)

    assert_equal true, found[:altered]
    assert_equal "M#{REPLACED}NAGER,SYSTEM", found[:name]
  end

  def test_practitioner_search_flags_the_altered_name_and_no_other
    replay("ORWU NEWPERS" => [ latin1("user-management", "newpers_pro", "Profile,Md") ])

    rows = RpmsRpc::Practitioner.search("PRO")
    altered, clean = rows.partition { |row| row[:ien] == "206" }

    assert_equal [ [ "P#{REPLACED}ofile,Md", true ] ], altered.map { |row| row.values_at(:name, :altered) }
    assert(clean.none? { |row| row.key?(:altered) }, clean.inspect)
  end

  # -- DataMapper's other paths

  def test_fetch_many_bang_parses_the_reply_so_its_rows_carry_the_flag
    replay("BGOVHF GET" => [ latin1("encounter-save", "save/8", "DIABETES") ])

    rows = RpmsRpc::HealthFactor.for_patient(990_054)

    assert_equal [ [ "STAGED D#{REPLACED}ABETES MANAGEMENT", true ] ], rows.map { |row| row.values_at(:category, :altered) }
  end

  def test_fetch_lines_says_altered_when_a_line_was_and_nothing_when_none_was
    replay("BEHOSICX SITEINFO" => [ latin1("behosicx-siteinfo", "current", "DEMO IHS CLINIC"), capture("behosicx-siteinfo", "current") ])

    altered = RpmsRpc::Site.current(4)
    clean = RpmsRpc::Site.current(4)

    assert_equal [ "D#{REPLACED}MO IHS CLINIC", true ], altered.values_at(:name, :altered)
    assert_equal altered.except(:altered, :name), clean.except(:name)
    refute clean.key?(:altered), clean.inspect
  end

  def test_fetch_scalar_reads_an_altered_string_as_text_that_says_so
    replay("ORWPT CWAD" => [ latin1("patient-brief-header", "cwad", "WA"), capture("patient-brief-header", "cwad") ])

    altered = RpmsRpc::DataMapper.patient_cwad.fetch_scalar("4")
    clean = RpmsRpc::DataMapper.patient_cwad.fetch_scalar("4")

    assert_equal "W#{REPLACED}", altered
    assert altered?(altered)
    assert_equal "WA", clean
    assert_instance_of String, clean
  end

  def test_fetch_text_reads_altered_text_as_text_that_says_so
    replay("ORWRP REPORT TEXT" => [ latin1("data-mapper-fetch", "report_text/1", "error"), capture("data-mapper-fetch", "report_text/1") ])

    altered = RpmsRpc::DataMapper.report_text.fetch_text("4", "IHS", "999", "", "", "", "")
    clean = RpmsRpc::DataMapper.report_text.fetch_text("4", "IHS", "999", "", "", "", "")

    assert_includes altered, "e#{REPLACED}ror"
    assert altered?(altered)
    assert_instance_of String, clean
    refute altered?(clean)
  end
end
