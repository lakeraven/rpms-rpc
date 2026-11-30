# frozen_string_literal: true

require_relative "live_helper"
require "rpms_rpc/api/progress_note"

# The note editor's title reads as the provider (rpms-rpc#957), each checked
# against FileMan where FileMan holds the answer:
#
# - ProgressNote.title_ien (TIU GET DOCUMENT TITLE): a note's title is its
#   TIU DOCUMENT (#8925) .01, read only for the note's own patient
#   (rpms-rpc#919): DFN 4's notes asked for DEMO,PATIENT TWO answer nil.
# - ProgressNote.title_print_name (TIU GET PRINT NAME): the seeded titles head
#   a note with their own NAME (#8925.1 .01), in mixed case or not.
# - ProgressNote.consult_title? (TIU IS THIS A CONSULT?): the seeded CARDIOLOGY
#   CONSULT title is one; the CLINICAL WARNING and TELEPHONE NOTE titles are not.
# - ProgressNote.record_flag_title? (TIU ISPRF): the demo image carries no
#   PATIENT RECORD FLAG title, so every title answers false.
# - ProgressNote.requires_cosignature? (TIU REQUIRES COSIGNATURE): the provider
#   needs no cosigner on these titles.
#
# When the seed changes, a spec fails and names what it expected. Reads only.
class NoteTitleReadsLiveTest < LiveSpec::Test
  runs_as :provider

  NOTES = [ 1, 5 ].freeze # seeded notes of DFN 4: a CLINICAL WARNING and a TELEPHONE NOTE
  DFN = 4                 # DEMO,PATIENT ONE
  OTHER_DFN = 99_902      # DEMO,PATIENT TWO, whose notes they are not
  CONSULT_TITLE = 251     # CARDIOLOGY CONSULT
  UNKNOWN_IEN = 999_999
  SEED_CHANGED = "the seed may have changed: is this the demo image?"

  def test_a_notes_title_is_its_document_definition
    NOTES.each do |note|
      filed = entry("8925", note, ".01").dig(".01", :internal).to_i
      assert_predicate filed, :positive?, "TIU DOCUMENT #{note} has no title; #{SEED_CHANGED}"
      assert_equal DFN.to_s, entry("8925", note, ".02").dig(".02", :internal), "TIU DOCUMENT #{note} is DFN #{DFN}'s; #{SEED_CHANGED}"
      assert_equal filed, RpmsRpc::ProgressNote.title_ien(DFN, note), "TIU GET DOCUMENT TITLE for note #{note}"
      assert_nil RpmsRpc::ProgressNote.title_ien(OTHER_DFN, note), "ProgressNote.title_ien(#{OTHER_DFN}, #{note}) answered DFN #{DFN}'s note"
    end
    assert_nil RpmsRpc::ProgressNote.title_ien(DFN, UNKNOWN_IEN)
  end

  def test_the_seeded_titles_print_their_own_name
    titles.each do |title|
      name = entry("8925.1", title, ".01").dig(".01", :external).to_s
      printed = RpmsRpc::ProgressNote.title_print_name(title)
      assert printed.to_s.casecmp?(name), "title #{title} (#{name}) printed as #{printed.inspect}"
    end
    assert_nil RpmsRpc::ProgressNote.title_print_name(UNKNOWN_IEN)
  end

  def test_only_the_consult_title_is_a_consult_title
    assert_equal "CARDIOLOGY CONSULT", entry("8925.1", CONSULT_TITLE, ".01").dig(".01", :external), SEED_CHANGED
    assert RpmsRpc::ProgressNote.consult_title?(CONSULT_TITLE)
    (titles - [ CONSULT_TITLE ]).each { |title| refute RpmsRpc::ProgressNote.consult_title?(title), "title #{title} read as a consult title" }
  end

  def test_no_seeded_title_is_a_record_flag_title
    titles.each { |title| refute RpmsRpc::ProgressNote.record_flag_title?(title), "title #{title} read as a record flag title" }
  end

  def test_the_provider_needs_no_cosigner
    titles.each { |title| refute RpmsRpc::ProgressNote.requires_cosignature?(title), "title #{title} needs a cosigner for the provider" }
  end

  private

  def titles
    @titles ||= NOTES.map { |note| entry("8925", note, ".01").dig(".01", :internal).to_i } + [ CONSULT_TITLE ]
  end

  def entry(file, ien, fields)
    got = RpmsRpc::DdrFileman.gets_entry(file: file, iens: "#{ien},", fields: fields, flags: "IE")
    flunk "DDR GETS on #{file} #{ien} failed: #{got.inspect}" if got.nil? || got[:error] || got[:fields].empty?
    got[:fields]
  end
end
