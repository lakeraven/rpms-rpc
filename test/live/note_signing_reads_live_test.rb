# frozen_string_literal: true

require_relative "live_helper"
require_relative "wire_reads"
require "rpms_rpc/api/progress_note"

# The note editor's signing checks and title list as the provider (rpms-rpc#957),
# each checked against FileMan where FileMan holds the answer:
#
# - ProgressNote.has_text? (ORWTIU CHKTXT): every seeded note of DFN 4 has
#   the text ProgressNote.fetch_text reads.
# - ProgressNote.request_reference (TIU GET REQUEST): no seeded note carries
#   a REQUEST (#8925 1405), so each answers nil.
# - ProgressNote.interdisciplinary_attachable and _receivable (TIU ID CAN
#   ATTACH, TIU ID CAN RECEIVE): a CWAD or consult title never attaches, and a
#   completed note neither attaches nor receives, each with the routine's
#   reason.
# - ProgressNote.authorize (TIU AUTHORIZATION): the provider may not EDIT
#   RECORD a completed note.
# - Each note read takes the patient and answers only the requested
#   patient's note (rpms-rpc#919): DFN 4's notes asked for DEMO,PATIENT TWO
#   answer nil, and so does a note not on file.
# - ProgressNote.titles (TIU LONG LIST OF TITLES): a page of the PROGRESS
#   NOTES class, each a #8925.1 title, in name order either way, and the next
#   page starts after the last name.
#
# When the seed changes, a spec fails and names what it expected. Reads only.
class NoteSigningReadsLiveTest < LiveSpec::Test
  include WireReads

  runs_as :provider

  DFN = 4 # DEMO,PATIENT ONE, whose notes the demo build seeds
  OTHER_DFN = 99_902 # DEMO,PATIENT TWO, whose notes they are not
  CLINICAL_WARNING = 15 # a CWAD title of #8925.1
  COMPLETED = "7" # TIU STATUS (#8925.6) COMPLETED
  UNKNOWN_IEN = 999_999
  PAGE = 44 # LONGLIST^TIUSRVD's page size
  SEED_CHANGED = "the seed may have changed: is this the demo image?"

  def test_each_seeded_note_has_its_text_and_no_request
    refute_empty notes, "DFN #{DFN} has no notes; #{SEED_CHANGED}"
    notes.each do |note|
      refute_empty RpmsRpc::ProgressNote.fetch_text(DFN, note[:ien]).to_s.strip, "note #{note[:ien]} has no text; #{SEED_CHANGED}"
      assert RpmsRpc::ProgressNote.has_text?(DFN, note[:ien]), "ORWTIU CHKTXT for note #{note[:ien]}"
      assert_empty note[:pieces][3].to_s, "note #{note[:ien]} carries a REQUEST; #{SEED_CHANGED}"
      assert_nil RpmsRpc::ProgressNote.request_reference(DFN, note[:ien]), "TIU GET REQUEST for note #{note[:ien]}"
    end
    assert_nil RpmsRpc::ProgressNote.has_text?(DFN, UNKNOWN_IEN), "a note not on file is not DFN #{DFN}'s"
    assert_nil RpmsRpc::ProgressNote.request_reference(DFN, UNKNOWN_IEN)
  end

  # ORWTIU CHKTXT, TIU GET REQUEST, TIU ID CAN ATTACH, TIU ID CAN RECEIVE and
  # TIU AUTHORIZATION take the note alone, so each read asks whose note it is
  # first and answers only the requested patient's: every seeded note of DFN
  # #{DFN} asked for DFN #{OTHER_DFN} answers nil.
  def test_each_note_read_answers_only_the_requested_patients_note
    refute_empty notes, "DFN #{DFN} has no notes; #{SEED_CHANGED}"
    notes.each do |note|
      ien = note[:ien]
      %i[has_text? request_reference interdisciplinary_attachable interdisciplinary_receivable authorize].each do |read|
        assert_nil RpmsRpc::ProgressNote.public_send(read, OTHER_DFN, ien),
                   "ProgressNote.#{read}(#{OTHER_DFN}, #{ien}) answered for DFN #{DFN}'s note"
      end
      refute_nil RpmsRpc::ProgressNote.authorize(DFN, ien), "ProgressNote.authorize(#{DFN}, #{ien}) did not ask"
    end
  end

  # CANDO^TIUSRVA: a completed note is not edited, so EDIT RECORD is no.
  def test_the_provider_may_not_edit_a_completed_note
    completed = notes.select { |n| n[:pieces][2] == COMPLETED }
    refute_empty completed, "DFN #{DFN} has no completed note; #{SEED_CHANGED}"
    completed.each { |note| assert_equal false, RpmsRpc::ProgressNote.authorize(DFN, note[:ien]), "EDIT RECORD on note #{note[:ien]}" }
  end

  def test_a_completed_note_takes_no_interdisciplinary_entry
    completed = notes.select { |n| n[:pieces][2] == COMPLETED }
    refute_empty completed, "DFN #{DFN} has no completed note; #{SEED_CHANGED}"
    completed.each do |note|
      title = note[:pieces][0].to_i
      attach = RpmsRpc::ProgressNote.interdisciplinary_attachable(DFN, note[:ien])
      refute attach[:attachable], "note #{note[:ien]} may be attached"
      expected = attach_refusal(title)
      assert_match expected, attach[:reason]
      receive = RpmsRpc::ProgressNote.interdisciplinary_receivable(DFN, note[:ien])
      refute receive[:receivable], "note #{note[:ien]} may receive an entry"
      assert_match(/may not ATTACH AN INTERDISCIPLINARY ENTRY TO this COMPLETED/, receive[:reason])
    end
    assert_includes completed.map { |n| n[:pieces][0].to_i }, CLINICAL_WARNING, "DFN #{DFN}'s CLINICAL WARNING; #{SEED_CHANGED}"
    assert_nil RpmsRpc::ProgressNote.interdisciplinary_attachable(DFN, UNKNOWN_IEN), "a note not on file is not DFN #{DFN}'s"
    assert_nil RpmsRpc::ProgressNote.interdisciplinary_receivable(DFN, UNKNOWN_IEN)
  end

  def test_a_page_of_titles_is_titles_of_the_definition_file_in_name_order
    page = RpmsRpc::ProgressNote.titles
    assert_equal PAGE, page.size, "the PROGRESS NOTES class has more than a page of titles; #{SEED_CHANGED}"
    page.each do |row|
      name, type = definitions.fetch(row[:ien].to_s) { flunk "title #{row[:ien]} is not on #8925.1" }
      assert_equal "DOC", type, "#{row[:name]} (#{row[:ien]}) is a title"
      synonym_of = row[:name][/<(.+)>\z/, 1]
      assert_equal name, synonym_of || row[:name], "row #{row.inspect} names its title"
    end
    names = page.map { |r| r[:name] }
    assert_equal names.sort, names
    following = RpmsRpc::ProgressNote.titles(from: names.last)
    refute_empty following
    assert_operator following.first[:name], :>, names.last, "the next page starts after #{names.last}"
    backwards = RpmsRpc::ProgressNote.titles(from: "ZZZ", direction: -1).map { |r| r[:name] }
    assert_equal backwards.sort.reverse, backwards
  end

  private

  # DFN's notes: { ien:, pieces: [title, patient, status, request] }.
  def notes
    @notes ||= listed("8925", ".01;.02;.05;1405").select { |e| e[:pieces][1] == DFN.to_s }
  end

  # Why a completed note of the title may not be attached (CANATTCH^TIUSRVA).
  def attach_refusal(title)
    return /CWAD Documents may not be Attached/ if title == CLINICAL_WARNING
    return /Consult Results may not be Attached/ if RpmsRpc::ProgressNote.consult_title?(title)

    /may not ATTACH this COMPLETED/
  end

  # #8925.1 by IEN: [NAME, TYPE].
  def definitions
    @definitions ||= listed("8925.1", ".01;.04").to_h { |e| [ e[:ien].to_s, e[:pieces] ] }
  end
end
