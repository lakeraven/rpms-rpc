# frozen_string_literal: true

require "rpms_rpc/api/agg"

# RpmsRpc::Agg.update_legal_names adding a legal name (proc "A", blank RIEN) on
# the build as PROFILE,REG (rpms-rpc#627): AG's edit lock, the proof read
# (#9000030), the patient's rows (DDR LISTER on #9000033's "C" index), DDR
# FILER ADD, then the edit of the new row through AGG UPDATE LEGAL NAMES. Every
# flow writes or locks, so this runs on a throwaway container only; the RIENs
# are the ones that container assigned. A flow whose result is not the one
# named raises, and nothing is written.
Agg = RpmsRpc::Agg
DAY = "06/15/2026"
MARRIAGE_CERTIFICATE = "25" # #9000030, TYPE "NL": passes the .04 screen
DIVORCE_DECREE = "26"       # #9000030, TYPE "NL"
SOCIAL_SECURITY_CARD = "29" # #9000030, TYPE "L": refused by the .04 screen
$legal_added = {} # rubocop:disable Style/GlobalVars

def expect(result, want)
  got = result.is_a?(Hash) ? result.slice(*want.keys) : result
  raise "expected #{want.inspect}, got #{result.inspect}" unless got == want

  result
end

def add(dfn, name, proof: MARRIAGE_CERTIFICATE, **extra)
  Agg.update_legal_names(dfn: dfn, proc: "A", rien: "",
                         params: { "AGGLNDTC" => DAY, "AGGLNMC" => name, "AGGLNPRF" => proof }.merge(extra))
end

CAPTURE = {
  rpc: "AGG UPDATE LEGAL NAMES", entry_point: "LEGL^AGGPTNAM",
  signed_on_as: "PROFILE,REG (PREG123, the front desk clerk test role's published demo pair; DUZ 207)",
  access: "PREG123", verify: "PREG123!!",
  note: "Run on a throwaway container: the add flows file #9000033 rows for DFN 990031 and DFN 990032 on " \
        "one date, and the edit flow changes the first row's proof.",
  calls: [
    { name: "filer_lacks_identifier", rpc: "DDR FILER", context: "CIAV VUECENTRIC",
      inputs: [ "ADD", { 1 => "9000033^.01^+1,^3260615", 2 => "9000033^.02^+1,^990033", 3 => "9000033^.03^+1,^SYNTH,THIRD" },
                "", {} ],
      about: "DDR FILER ADD of a #9000033 row without .04: UPDATE^DIE refuses it and files nothing" }
  ],
  flows: {
    "add" => { about: "update_legal_names adds DFN 990031's legal name with its proof and document number",
               run: lambda {
                 $legal_added["990031"] = expect(add(990_031, "SYNTH,LEGAL", "AGGLGDOC" => "MC-0615"), success: true) # rubocop:disable Style/GlobalVars
               } },
    "add_other" => { about: "update_legal_names adds DFN 990032's legal name on the same date: a row of its own",
                     run: -> { expect(add(990_032, "SYNTH,OTHER"), success: true) } },
    "repeat" => { about: "update_legal_names repeats DFN 990031's add: refused, nothing filed",
                  run: -> { expect(add(990_031, "SYNTH,LEGAL"), error: :legal_name_exists) } },
    "proof_wrong_type" => { about: "update_legal_names adds with a proof whose TYPE has no N",
                            run: -> { expect(add(990_031, "SYNTH,THIRD", proof: SOCIAL_SECURITY_CARD), error: :proof_unverified) } },
    "proof_not_on_file" => { about: "update_legal_names adds with a proof no #9000030 entry has",
                             run: -> { expect(add(990_031, "SYNTH,THIRD", proof: "999999"), error: :proof_unverified) } },
    "unknown_patient" => { about: "update_legal_names adds for DFN 999999999, which no patient has",
                           run: -> { expect(add(999_999_999, "SYNTH,THIRD"), error: :invalid_dfn) } },
    "edit_proof" => { about: "update_legal_names edits the proof of DFN 990031's new row",
                      run: lambda {
                        rien = $legal_added.fetch("990031").fetch(:ien) # rubocop:disable Style/GlobalVars
                        expect(Agg.update_legal_names(dfn: 990_031, proc: "", rien: rien, params: { "AGGLNPRF" => DIVORCE_DECREE }),
                               success: true, ien: rien)
                      } }
  }
}.freeze
