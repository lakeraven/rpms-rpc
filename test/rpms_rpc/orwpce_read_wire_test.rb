# frozen_string_literal: true

require "minitest/autorun"
require "rpms_rpc"
require_relative "orwpce_read_helpers"

# Issue #286: the ORWPCE read parsers on reply shapes the pinned build does not
# produce on demand: an appointment-linked visit, malformed and empty visit
# strings, comment indexes, a trailing empty line, and a record type the parser
# does not model. The build's own replies are read through ClinicalEvent in
# test/rpms_rpc/api/clinical_event_test.rb (captured replies) and live in
# test/live/clinical_event_note_patient_live_test.rb,
# test/live/encounter_pick_lists_live_test.rb and
# test/live/note_and_vitals_reads_live_test.rb (rpms-rpc#347).
class OrwpceReadWireTest < Minitest::Test
  include OrwpceReadHelpers

  # -- ORWPCE HASVISIT -------------------------------------------------------
  # Wire bodies: -1 none; 0 stand-alone visit; 1 visit linked to an appointment.

  # ORWPCE.m:123 ($$VST2APPT^PXAPI): no seeded visit on the pinned image is
  # appointment-linked, so "1" is exercised synthetically.
  def test_hasvisit_synthetic_one_is_visit_with_appointment
    mapping = mapping_for("ORWPCE HASVISIT")
    assert_equal true, mapping.parse_scalar("1")
    assert_equal :appointment, mapping.parse_hasvisit_status("1")
  end

  def test_hasvisit_synthetic_minus_one_is_no_visit
    mapping = mapping_for("ORWPCE HASVISIT")
    refute mapping.parse_scalar("-1")
    assert_equal :none, mapping.parse_hasvisit_status("-1")
  end

  # -- ORWPCE NOTEVSTR -------------------------------------------------------

  def test_notevstr_empty_body_parses_as_none
    mapping = mapping_for("ORWPCE NOTEVSTR")
    assert_nil mapping.parse_visit_string("")
  end

  def test_notevstr_malformed_visit_strings_parse_as_none
    mapping = mapping_for("ORWPCE NOTEVSTR")
    [ ";;", ";3260902.0255;A", "abc;3260902.0255;A", "3;;A" ].each do |bad|
      assert_nil mapping.parse_visit_string(bad), bad.inspect
    end
  end

  def test_notevstr_visit_string_with_empty_service_category
    mapping = mapping_for("ORWPCE NOTEVSTR")
    row = mapping.parse_visit_string("3;3260902.0255;")
    assert_equal 3, row[:location_ien]
    assert_equal "3260902.0255", row[:datetime_raw]
    assert_nil row[:service_category]
  end

  # -- ORWPCE GET SKIN TEST TYPE ---------------------------------------------

  def test_skin_test_type_trailing_empty_line_yields_no_row
    mapping = mapping_for("ORWPCE GET SKIN TEST TYPE")
    assert_equal 2, mapping.parse_many([ "2^PPD", "6^TETANUS", "" ]).size
  end

  # -- ORWPCE PCE4NOTE -------------------------------------------------------
  #
  # Unknown record types are kept on the bundle as opaque entries (record_type +
  # raw line) so forward-compatible hosts can log them without treating them as
  # modeled clinical data.

  def test_pce4note_models_comment_index_and_comment_lines
    mapping = mapping_for("ORWPCE PCE4NOTE")
    lines = [
      "HDR^0^^3;3260902.0255;A^4^1",
      "POV^J20.9^^narr^1^4^^^^2",
      "COM^2^POV comment text",
      "CPT^99213^^Proc^1^4^^^25^1",
      "COM^1^CPT comment",
      "IMM^272^^name^^4^x^y^^3"
    ]
    bundle = mapping.parse_note_bundle(lines)

    pov = bundle.fetch(:diagnoses).first
    assert_equal 2, pov[:comment_index]

    cpt = bundle.fetch(:procedures).first
    assert_equal "99213", cpt[:code]
    assert_equal "25", cpt[:modifiers]
    assert_equal 1, cpt[:comment_index]

    assert_equal 3, bundle.fetch(:immunizations).first[:comment_index]
    assert_equal({ 2 => "POV comment text", 1 => "CPT comment" }, bundle.fetch(:comments))
  end

  def test_pce4note_comment_index_is_piece_ten_not_eleven
    mapping = mapping_for("ORWPCE PCE4NOTE")
    lines = [
      "HDR^0^^3;3260902.0255;A^4^1",
      "POV^J20.9^^narr^1^4^^^^^999"
    ]
    bundle = mapping.parse_note_bundle(lines)

    assert_nil bundle.fetch(:diagnoses).first[:comment_index]
  end

  def test_pce4note_ped_and_xam_rows_expose_comment_index_on_piece_ten
    mapping = mapping_for("ORWPCE PCE4NOTE")
    lines = [
      "HDR^0^^3;3260902.0255;A^4^1",
      "PED^1611^^topic^U^4^^^^3",
      "XAM^28^^FOOT^N^4^^^^2"
    ]
    bundle = mapping.parse_note_bundle(lines)

    assert_equal 3, bundle.fetch(:patient_education).first[:comment_index]
    xam = bundle.fetch(:exams).first
    assert_equal "28", xam[:exam_ien]
    assert_equal 2, xam[:comment_index]
  end

  def test_pce4note_keeps_unknown_record_types_as_opaque_entries
    lines = [ "HDR^0^^3;3260902.0255;A^4^1", "POV^J20.9^^narr^1^4^^^^", "ZZZ^1^2^synthetic" ]
    bundle = mapping_for("ORWPCE PCE4NOTE").parse_note_bundle(lines)

    unknown = bundle.fetch(:opaque_records).find { |r| r[:record_type] == "ZZZ" }
    refute_nil unknown
    assert_equal "ZZZ^1^2^synthetic", unknown[:raw]
    assert_equal 1, bundle.fetch(:diagnoses).size, "a modeled record beside it is still modeled"
  end
end
