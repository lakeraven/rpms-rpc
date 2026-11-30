# Patient binding (#919)

Each finder that reads a patient's record by its id answers only the requested patient's record.
It binds the id to the patient through one of the patient's own lists, or a read that names the record's patient, before it reads anything else.
An id that is not the patient's answers nil (the `ClinicalEvent` reads raise `NotePatientMismatchError`), and only the binding read is sent.

The shared reads are `PatientVisit.read` (BEHOENCX GETVISIT, the visit's patient) and `PatientNote` (TIU GET ALERT INFO, the note's patient).

A new finder that takes a record id adds its row here, in the same PR, with the read it binds through.
`test/rpms_rpc/patient_binding_test.rb` fails when a GET shape whose path names a patient record's id (a visit, note, consult, order, measurement, medication, problem, immunization, referral or behavioral health record) has no row, or a row names a method the gem does not have.
Ids that name a definition (a clinic, a title, a reminder, a drug, a template) or the signed-on user's own alerts are not patient records and are not listed.

| Finder | Binds to its patient through |
|---|---|
| `Medication.find` | the patient's medications: ORQQPS LIST from FileMan date 1 |
| `Immunization.find` | the patient's immunization history: BGOVIMM GET |
| `Measurement.find` | the patient's V MEASUREMENTs: DDR LISTER on the patient index (AC) |
| `Measurement.for_visit` | the visit's patient: `PatientVisit.read` |
| `Referral.find` | the patient's referrals: BMC SEARCH REFERRAL |
| `Referral.follow_up_state` | the patient's referrals: BMC SEARCH REFERRAL |
| `Referral.print` | the patient's referrals: BMC SEARCH REFERRAL |
| `Consult.find` | the patient's requests: ORQQCN LIST |
| `Consult.resubmittable` | the patient's requests: ORQQCN LIST |
| `ChiefComplaint.for_visit` | the visit's patient: `PatientVisit.read` |
| `Pov.for_visit` | the visit's patient: `PatientVisit.read` |
| `PatientEducation.problem_linked` | the visit's patient: `PatientVisit.read` |
| `Encounter.activity_time` | the visit's patient: `PatientVisit.read` |
| `ClinicalReview.for_visit` | the visit's patient: `PatientVisit.read` |
| `Encounter.providers` | the server: BEHOENCX GETPRV takes the DFN and resolves the visit for it (VIS2VSTR^BEHOENCX) |
| `EmergencyRoom.visit` | the record's patient: ER VISIT (#9009080) .02, read with the record |
| `ProgressNote.fetch_text` | the note's patient: `PatientNote` |
| `ESignature.which_action` | the note's patient: `PatientNote` |
| `ClinicalEvent.note_visit_string` | the note's patient: `PatientNote` |
| `ClinicalEvent.visit_for_note` | the note's patient: `PatientNote` |
| `ClinicalEvent.has_visit?` | the note's patient: `PatientNote` |
| `ClinicalEvent.visit_status` | the note's patient: `PatientNote` |
| `ClinicalEvent.pce_for_note` | the note's patient: `PatientNote` |
| `ProgressNote.title_ien` | the note's patient: `PatientNote` |
| `ProgressNote.request_reference` | the note's patient: `PatientNote` |
| `ProgressNote.has_text?` | the note's patient: `PatientNote` |
| `ProgressNote.authorize` | the note's patient: `PatientNote` |
| `ProgressNote.interdisciplinary_attachable` | the note's patient: `PatientNote` |
| `ProgressNote.interdisciplinary_receivable` | the note's patient: `PatientNote` |
| `Problem.details` | the patient's problems: ORQQPL PROBLEM LIST, every status |
| `Problem.integrated_entry` | the patient's problems: ORQQPL PROBLEM LIST, every status |
| `Problem.audit_history` | the patient's problems: ORQQPL PROBLEM LIST, every status |
| `Problem.comments` | the patient's problems: ORQQPL PROBLEM LIST, every status |
| `Problem.edit_load` | the patient's problems: ORQQPL PROBLEM LIST, every status |
| `Order.result` | the patient's orders: ORWORR AGET, the :all filter |
| `Order.result_history` | the patient's orders: ORWORR AGET, the :all filter |
| `Order.action_text` | the patient's orders: ORWORR AGET, the :all filter |
| `Order.summaries` | the patient's orders: ORWORR AGET, the :all filter |
| `BehavioralHealth.visit_information` | not yet bound: needs BH records to prove |
| `BehavioralHealth.visit_activity` | not yet bound: needs BH records to prove |
| `BehavioralHealth.visit_chief_complaint` | not yet bound: needs BH records to prove |
| `BehavioralHealth.visit_comment_appointment` | not yet bound: needs BH records to prove |
| `BehavioralHealth.visit_soap` | not yet bound: needs BH records to prove |
| `BehavioralHealth.visit_screenings` | not yet bound: needs BH records to prove |
| `BehavioralHealth.visit_axis_ii` | not yet bound: needs BH records to prove |
| `BehavioralHealth.visit_axis_iii` | not yet bound: needs BH records to prove |
| `BehavioralHealth.visit_axis_iv` | not yet bound: needs BH records to prove |
| `BehavioralHealth.visit_axis_v` | not yet bound: needs BH records to prove |
| `BehavioralHealth.visit_assessment` | not yet bound: needs BH records to prove |
| `BehavioralHealth.suicide_form` | not yet bound: needs BH records to prove |
| `BehavioralHealth.suicide_form_contributing_factors` | not yet bound: needs BH records to prove |
| `BehavioralHealth.suicide_form_methods` | not yet bound: needs BH records to prove |
| `BehavioralHealth.suicide_form_substances` | not yet bound: needs BH records to prove |
| `BehavioralHealth.treatment_plan` | not yet bound: needs BH records to prove |
| `BehavioralHealth.treatment_plan_narrative` | not yet bound: needs BH records to prove |
| `BehavioralHealth.treatment_plan_participants` | not yet bound: needs BH records to prove |
| `BehavioralHealth.treatment_plan_reviews` | not yet bound: needs BH records to prove |
| `BehavioralHealth::CaseManagement.case_management` | not yet bound: needs BH records to prove |
| `BehavioralHealth::Encounters.mhss_record_display` | not yet bound: needs BH records to prove |
| `BehavioralHealth::Encounters.mhss_record_summary` | not yet bound: needs BH records to prove |
| `BehavioralHealth::Encounters.pcc_visit?` | not yet bound: needs BH records to prove |
| `BehavioralHealth::Encounters.pcc_visit_choices` | not yet bound: needs BH records to prove |
| `BehavioralHealth::Encounters.pcc_visit_display` | not yet bound: needs BH records to prove |
| `BehavioralHealth::Encounters.signature_status` | not yet bound: needs BH records to prove |
| `BehavioralHealth::Encounters.suicide_form_other_information` | not yet bound: needs BH records to prove |
| `BehavioralHealth::Encounters.tiu_document` | not yet bound: needs BH records to prove |
| `BehavioralHealth::Groups.group_information` | not yet bound: needs BH records to prove |
| `BehavioralHealth::Groups.group_patients` | not yet bound: needs BH records to prove |
| `BehavioralHealth::Groups.group_pov` | not yet bound: needs BH records to prove |
| `BehavioralHealth::Groups.group_cpt` | not yet bound: needs BH records to prove |
| `BehavioralHealth::Groups.group_edu` | not yet bound: needs BH records to prove |
| `BehavioralHealth::Groups.group_soap` | not yet bound: needs BH records to prove |
| `BehavioralHealth::Groups.group_secondary_providers` | not yet bound: needs BH records to prove |
