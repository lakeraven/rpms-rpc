# Patient binding (#919)

Each finder that reads a patient's record by its id answers only the requested patient's record.
It binds the id to the patient through one of the patient's own lists, or a read that names the record's patient, before it reads anything else.
An id that is not the patient's answers nil (the `ClinicalEvent` reads raise `NotePatientMismatchError`), and only the binding read is sent.

The shared reads are `PatientVisit.read` (BEHOENCX GETVISIT, the visit's patient), `PatientNote` (TIU GET ALERT INFO, the note's patient) and, for behavioral health records, `BehavioralHealth::PatientRecords` (the patient's own AMHG list, under AMHGRPC as the reads run).

A new finder that takes a record id adds its row here, in the same PR, with the read it binds through.
`test/rpms_rpc/patient_binding_test.rb` fails when a GET shape that takes a patient record's id (a visit, note, consult, order, measurement, medication, problem, immunization, referral or behavioral health record), in its path or as an argument, has no row, or a row names a method the gem does not have.
Ids that name a definition (a clinic, a title, a reminder, a drug, a template) or the signed-on user's own alerts are not patient records and are not listed.

| Finder | Binds to its patient through |
|---|---|
| `Medication.find` | the patient's medications: ORQQPS LIST from FileMan date 1 |
| `Bcma.med_administrations` | the patient's own BCMA cover sheet: PSB COVERSHEET1 takes the DFN, each order it lists names its patient (ORD ^2), and an order of another patient raises; `order_ien:` filters that list |
| `Immunization.find` | the patient's immunization history: BGOVIMM GET |
| `Measurement.find` | the patient's V MEASUREMENTs: DDR LISTER on the patient index (AC) |
| `Measurement.for_visit` | the visit's patient: `PatientVisit.read` |
| `Measurement.latest` | the server: BGOVMSR LAST takes the DFN and reads the patient's own index (AA); `visit_ien:` filters that list |
| `Referral.find` | the patient's referrals: BMC SEARCH REFERRAL |
| `Referral.follow_up_state` | the patient's referrals: BMC SEARCH REFERRAL |
| `Referral.print` | the patient's referrals: BMC SEARCH REFERRAL |
| `Consult.find` | the patient's requests: ORQQCN LIST |
| `Consult.resubmittable` | the patient's requests: ORQQCN LIST |
| `Consult.fetch_text` | the patient's requests: ORQQCN LIST |
| `ChiefComplaint.for_visit` | the visit's patient: `PatientVisit.read` |
| `Pov.for_visit` | the visit's patient: `PatientVisit.read` |
| `Pov.injury?` | the visit's patient: `PatientVisit.read` |
| `PatientEducation.problem_linked` | the visit's patient: `PatientVisit.read` |
| `PatientEducation.for_patient` | the server: BGOVPED GET takes the DFN and reads the patient's own index; `visit_ien:` filters that list |
| `Encounter.activity_time` | the visit's patient: `PatientVisit.read` |
| `ClinicalReview.for_visit` | the visit's patient: `PatientVisit.read` |
| `Phr.referrals_for_visits` | each visit's patient: `PatientVisit.read`; nil unless every visit is the patient's |
| `Encounter.providers` | the server: BEHOENCX GETPRV takes the DFN and resolves the visit for it (VIS2VSTR^BEHOENCX) |
| `Encounter.data_entry` | the server: BEHOENP1 LOAD takes the DFN and answers nothing for a visit of another patient (VIS2VSTR^BEHOENCX); a visit row naming another patient raises |
| `Encounter.clinic_stop` | the visit's patient: `PatientVisit.read` |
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
| `ProgressNote.saved_state` | the note's patient: `PatientNote` |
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
| `Order.controlled_substance?` | the patient's orders: ORWORR AGET, the :all filter |
| `Order.find` | the patient's orders: ORWORR AGET, the :all filter |
| `Order.patient_event_ien` | the patient's orders: ORWORR AGET, the :all filter |
| `Order.event` | the patient's delayed events: OREVNTX PAT |
| `Order.action_validity` | the patient's orders: ORWORR AGET, the :all filter |
| `Order.signature_required?` | the patient's orders: ORWORR AGET, the :all filter |
| `Order.copies_to_print` | the patient's orders: ORWORR AGET, the :all filter |
| `Order.session_checks` | the patient's orders: ORWORR AGET, the :all filter |
| `Order.clinical_indications` | the server: ORWDXIHS CLININD takes the DFN and reads the patient's own problems; `visit_ien:` marks those the visit addresses |
| `BehavioralHealth.visit_information` | the patient's BH visits: AMHG GET VISITS, every date |
| `BehavioralHealth.visit_activity` | the patient's BH visits: AMHG GET VISITS, every date |
| `BehavioralHealth.visit_chief_complaint` | the patient's BH visits: AMHG GET VISITS, every date |
| `BehavioralHealth.visit_comment_appointment` | the patient's BH visits: AMHG GET VISITS, every date |
| `BehavioralHealth.visit_soap` | the patient's BH visits: AMHG GET VISITS, every date |
| `BehavioralHealth.visit_screenings` | the patient's BH visits: AMHG GET VISITS, every date |
| `BehavioralHealth.visit_axis_ii` | the patient's BH visits: AMHG GET VISITS, every date |
| `BehavioralHealth.visit_axis_iii` | the patient's BH visits: AMHG GET VISITS, every date |
| `BehavioralHealth.visit_axis_iv` | the patient's BH visits: AMHG GET VISITS, every date |
| `BehavioralHealth.visit_axis_v` | the patient's BH visits: AMHG GET VISITS, every date |
| `BehavioralHealth.visit_assessment` | the patient's intake documents: AMHG GET INTAKE DOCUMENTS, each program |
| `BehavioralHealth.suicide_form` | the patient's suicide forms: AMHG GET SUICIDE FORMS, every date |
| `BehavioralHealth.suicide_form_contributing_factors` | the patient's suicide forms: AMHG GET SUICIDE FORMS, every date |
| `BehavioralHealth.suicide_form_methods` | the patient's suicide forms: AMHG GET SUICIDE FORMS, every date |
| `BehavioralHealth.suicide_form_substances` | the patient's suicide forms: AMHG GET SUICIDE FORMS, every date |
| `BehavioralHealth.treatment_plan` | the patient's treatment plans: AMHG GET TREATMENT PLANS, every date |
| `BehavioralHealth.treatment_plan_narrative` | the patient's treatment plans: AMHG GET TREATMENT PLANS, every date |
| `BehavioralHealth.treatment_plan_participants` | the patient's treatment plans: AMHG GET TREATMENT PLANS, every date |
| `BehavioralHealth.treatment_plan_reviews` | the patient's treatment plans: AMHG GET TREATMENT PLANS, every date |
| `BehavioralHealth::CaseManagement.case_management` | the patient's cases: AMHG GET CASE DATES, every date |
| `BehavioralHealth::Encounters.mhss_record_display` | the patient's BH visits: AMHG GET VISITS, every date |
| `BehavioralHealth::Encounters.mhss_record_summary` | the patient's BH visits: AMHG GET VISITS, every date |
| `BehavioralHealth::Encounters.pcc_visit?` | the patient's BH visits: AMHG GET VISITS, every date |
| `BehavioralHealth::Encounters.pcc_visit_choices` | the patient's BH visits: AMHG GET VISITS, every date |
| `BehavioralHealth::Encounters.pcc_visit_display` | the visit's patient: `PatientVisit.read` |
| `BehavioralHealth::Encounters.signature_status` | the patient's BH visits: AMHG GET VISITS, every date |
| `BehavioralHealth::Encounters.suicide_form_other_information` | the patient's suicide forms: AMHG GET SUICIDE FORMS, every date |
| `BehavioralHealth::Encounters.suicide_form_display` | the patient's suicide forms: AMHG GET SUICIDE FORMS, every date |
| `BehavioralHealth::Encounters.encounter_form` | the patient's BH visits: AMHG GET VISITS, every date |
| `BehavioralHealth::Encounters.pcc_problem_display` | the patient's PCC problems: AMHG GET PCC PROBLEM LIST, active and inactive |
| `BehavioralHealth::Encounters.tiu_document` | by `file`: the patient's BH visits, intake documents, treatment plans, or the group's own patients |
| `BehavioralHealth::Encounters.tiu_field` | a record on file, by `file`: the patient's BH visits, intake documents, treatment plans, or the group's own patients |
| `BehavioralHealth::Groups.group_information` | the group's own patients: AMHG GET GROUP PATIENTS |
| `BehavioralHealth::Groups.group_patients` | the group's own patients: AMHG GET GROUP PATIENTS |
| `BehavioralHealth::Groups.group_pov` | the group's own patients: AMHG GET GROUP PATIENTS |
| `BehavioralHealth::Groups.group_cpt` | the group's own patients: AMHG GET GROUP PATIENTS |
| `BehavioralHealth::Groups.group_edu` | the group's own patients: AMHG GET GROUP PATIENTS |
| `BehavioralHealth::Groups.group_soap` | the group's own patients: AMHG GET GROUP PATIENTS |
| `BehavioralHealth::Groups.group_secondary_providers` | the group's own patients: AMHG GET GROUP PATIENTS |
