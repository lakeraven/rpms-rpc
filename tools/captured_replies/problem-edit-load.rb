# frozen_string_literal: true

require "rpms_rpc/api/problem"

# ORQQPL EDIT LOAD (EDLOAD^ORQQPL1) through Problem.edit_load, as PROFILE,MD,
# at DEMO IHS CLINIC (INSTITUTION 7819). Setup files one problem for synthetic
# seed patient DFN 990055 through Problem.add (BGOPROB SET, as problem-write.rb
# does), then removes it with ORQQPL DELETE, whose reason is filed as a note
# by the provider at the institution (NEWNOTE^GMPLSAVE), and puts it back
# with ORQQPL REPLACE, so the edit load has a note to send. Run on a fresh
# throwaway container: each run files one more problem. rpms-rpc#957.
Problem = RpmsRpc::Problem
FILED = {} # the problem setup files, for the flows

CAPTURE = {
  rpc: "ORQQPL EDIT LOAD", entry_point: "EDLOAD^ORQQPL1",
  signed_on_as: "PROFILE,MD (PMD123, a published demo pair; DUZ 206)",
  access: "PMD123", verify: "PMD123!!",
  note: "Setup files one problem for synthetic DFN 990055 (Problem.add: ICD F32.9, location 7819, Chronic), " \
        "removes it (ORQQPL DELETE, reason 'Entered in error', filed as PROFILE,MD's note at 7819) and puts it " \
        "back (ORQQPL REPLACE). Problem 1 is DEMO,PATIENT TWO's (DFN 99902), a seeded problem with no note.",
  setup: lambda { |client|
    RpmsRpc.configure { |cfg| cfg.client = client }
    added = Problem.add(990_055, icd_code: "F32.9", description: "SYNTH CAPTURE EDIT LOAD", location_ien: "7819",
                                 status: "Chronic", onset_date: "11/01/2026")
    abort "setup: Problem.add did not file the problem: #{added.inspect}" unless added[:success]
    ien = added[:ien].to_s
    deleted = client.call_rpc("ORQQPL DELETE", ien, "206", "7819", "Entered in error").first.to_s
    abort "setup: ORQQPL DELETE answered #{deleted.inspect}" unless deleted == "1"
    replaced = client.call_rpc("ORQQPL REPLACE", ien).first.to_s
    abort "setup: ORQQPL REPLACE answered #{replaced.inspect}" unless replaced == "1"
    FILED[:ien] = ien
    {}
  },
  flows: {
    "edit_load_seed" => { about: "edit_load of seeded problem 1 for its patient, DFN 99902, as provider 206 at 7819",
                          run: -> { Problem.edit_load(99_902, 1, provider_duz: 206, institution_ien: 7819) } },
    "edit_load_filed" => { about: "edit_load of the problem setup filed, as provider 206 at 7819: its fields and 206's note",
                           run: -> { Problem.edit_load(990_055, FILED.fetch(:ien), provider_duz: 206, institution_ien: 7819) } },
    "edit_load_filed_another_provider" => {
      about: "edit_load of the problem setup filed, as provider 12 at 7819: 206's note is not 12's",
      run: -> { Problem.edit_load(990_055, FILED.fetch(:ien), provider_duz: 12, institution_ien: 7819) }
    }
  }
}.freeze
