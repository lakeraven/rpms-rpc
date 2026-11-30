# frozen_string_literal: true

require_relative "mappings"

module RpmsRpc
  # One of the patient's visits, for the reads that name a visit by its IEN
  # alone (rpms-rpc#919): BGOCC GET, BGOVMSR GET, BGOVPOV GET, BGOVPED2
  # GETPVED, BGOVTM GET and BGOVUPD GET each take the visit and no patient
  # (BGOVUPD GET is sent the DFN, and lists by the visit alone). So each of
  # those reads takes the patient too and asks here first.
  module PatientVisit
    module_function

    # The visit's BEHOENCX GETVISIT row (GETVISIT^BEHOENCX, BEHOENCX.m:8-15:
    # LOC^VDT^SVC^PAT^VID^LOCKED, read as DataMapper :encounter_visit) when
    # its patient (PAT) is the DFN, else nil: a visit not on file or deleted
    # answers an empty reply, and another patient's visit names that
    # patient. ClinicalReview.record binds its visit the same way.
    def read(dfn, visit_ien)
      visit = DataMapper.encounter_visit.fetch_one(visit_ien.to_s)
      visit if visit && visit[:patient_dfn] == dfn.to_i
    end
  end
end
