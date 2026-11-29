# frozen_string_literal: true

require "rpms_rpc/api/patient"

# RpmsRpc::Patient.open on the demo build as the provider test role, who holds
# no DG SENSITIVITY key. TANGO,MARLOWE (DFN 990020) is the demo build's
# sensitive record; DEMO,PATIENT TWO (DFN 99902) is not. The acknowledged flow
# sends DG SENSITIVE RECORD BULLETIN, which files a DG SECURITY LOG entry and a
# bulletin, so this runs on a throwaway container only.
CAPTURE = {
  rpc: "DG SENSITIVE RECORD ACCESS", entry_point: "PTSEC^DGSEC4",
  signed_on_as: "PROFILE,MD (PMD123, the provider test role's published demo pair)",
  access: "PMD123", verify: "PMD123!!",
  note: "Run on a throwaway container: the acknowledged flow files a DG SECURITY LOG (#38.1) access entry " \
        "and a sensitive-record bulletin for DFN 990020.",
  flows: {
    "not_sensitive" => { about: "Patient.open(99902), a record that is not sensitive",
                         run: -> { RpmsRpc::Patient.open(99_902) } },
    "sensitive" => { about: "Patient.open(990020), a sensitive record: the warning",
                     run: -> { RpmsRpc::Patient.open(990_020) } },
    "acknowledged" => { about: "Patient.open(990020, acknowledge: true): the check again, then the bulletin",
                        run: -> { RpmsRpc::Patient.open(990_020, acknowledge: true) } }
  }
}.freeze
