# frozen_string_literal: true

require "rpms_rpc/api/behavioral_health"
require "rpms_rpc/api/ddr_fileman"
%w[case_management encounters groups intake].each { |m| require "rpms_rpc/api/behavioral_health/#{m}" }

# Each Behavioral Health read of one record by its id, recorded as flows as the
# bh_provider test role (PROFILE,BH) on the demo image, which carries the BH
# records of the panel patient QUEBEC,SAGE (DFN 990017; openrpms SEEDBH): two
# BH visits linked to PCC visits, a treatment plan, two suicide forms and an
# intake. Setup adds a case and a group for her through the BH GUI's own saves
# (AMHG SAVE CASE MANAGEMENT, AMHG SAVE GROUP DATA). Each read takes the patient
# and answers only her record: one flow asks for it as DFN 990017, and the
# <read>_another_patients flow asks for the same record as ROMEO,FINLEY (DFN
# 990018), who has no BH record. rpms-rpc#919.
BH = RpmsRpc::BehavioralHealth
BINDING = {}
OWN = 990_017
OTHER = 990_018

def amhg_saved!(client, rpc, wire)
  reply = client.with_context(BH::CONTEXT) { client.call_rpc_global_array(rpc, wire) }.to_s
  row = reply.split("\x00", 2).last.to_s.split("\x1f").first.to_s.split("\x1e").map { |r| r.delete_prefix("\n") }.reject(&:empty?)[1]
  raise "#{rpc} answered #{reply.inspect}" unless row.to_s.match?(/\A[1-9]\d*\z/)

  row
end

def record(key) = BINDING.fetch(key)

reads = {
  "visit_information" => [ :visit, ->(dfn, v) { BH.visit_information(dfn, v) } ],
  "visit_activity" => [ :visit, ->(dfn, v) { BH.visit_activity(dfn, v) } ],
  "visit_chief_complaint" => [ :visit, ->(dfn, v) { BH.visit_chief_complaint(dfn, v) } ],
  "visit_comment_appointment" => [ :visit, ->(dfn, v) { BH.visit_comment_appointment(dfn, v) } ],
  "visit_soap" => [ :visit, ->(dfn, v) { BH.visit_soap(dfn, v) } ],
  "visit_screenings" => [ :screened_visit, ->(dfn, v) { BH.visit_screenings(dfn, v) } ],
  "visit_axis_ii" => [ :visit, ->(dfn, v) { BH.visit_axis_ii(dfn, v) } ],
  "visit_axis_iii" => [ :visit, ->(dfn, v) { BH.visit_axis_iii(dfn, v) } ],
  "visit_axis_iv" => [ :visit, ->(dfn, v) { BH.visit_axis_iv(dfn, v) } ],
  "visit_axis_v" => [ :visit, ->(dfn, v) { BH.visit_axis_v(dfn, v) } ],
  "visit_assessment" => [ :intake, ->(dfn, i) { BH.visit_assessment(dfn, intake_ien: i) } ],
  "suicide_form" => [ :form, ->(dfn, f) { BH.suicide_form(dfn, f) } ],
  "suicide_form_contributing_factors" => [ :form, ->(dfn, f) { BH.suicide_form_contributing_factors(dfn, f) } ],
  "suicide_form_methods" => [ :form, ->(dfn, f) { BH.suicide_form_methods(dfn, f) } ],
  "suicide_form_substances" => [ :form, ->(dfn, f) { BH.suicide_form_substances(dfn, f) } ],
  "treatment_plan" => [ :plan, ->(dfn, p) { BH.treatment_plan(dfn, p) } ],
  "treatment_plan_narrative" => [ :plan, ->(dfn, p) { BH.treatment_plan_narrative(dfn, p) } ],
  "treatment_plan_participants" => [ :plan, ->(dfn, p) { BH.treatment_plan_participants(dfn, p) } ],
  "treatment_plan_reviews" => [ :plan, ->(dfn, p) { BH.treatment_plan_reviews(dfn, p) } ],
  "case_management" => [ :case, ->(dfn, c) { BH::CaseManagement.case_management(dfn, c) } ],
  "mhss_record_display" => [ :visit, ->(dfn, v) { BH::Encounters.mhss_record_display(dfn, v) } ],
  "mhss_record_summary" => [ :visit, ->(dfn, v) { BH::Encounters.mhss_record_summary(dfn, v) } ],
  "pcc_visit" => [ :visit, ->(dfn, v) { BH::Encounters.pcc_visit?(dfn, v) } ],
  "pcc_visit_choices" => [ :visit, ->(dfn, v) { BH::Encounters.pcc_visit_choices(dfn, v) } ],
  "pcc_visit_display" => [ :pcc_visit, ->(dfn, v) { BH::Encounters.pcc_visit_display(dfn, v) } ],
  "signature_status" => [ :visit, ->(dfn, v) { BH::Encounters.signature_status(dfn, v) } ],
  "suicide_form_other_information" => [ :form, ->(dfn, f) { BH::Encounters.suicide_form_other_information(dfn, f) } ],
  "tiu_document" => [ :visit, ->(dfn, v) { BH::Encounters.tiu_document(dfn, v, tiu_field: 1108) } ],
  "tiu_field" => [ :visit, ->(dfn, v) { BH::Encounters.tiu_field(dfn, 3101, record_ien: v) } ],
  "group_information" => [ :group, ->(dfn, g) { BH::Groups.group_information(dfn, g) } ],
  "group_patients" => [ :group, ->(dfn, g) { BH::Groups.group_patients(dfn, g) } ],
  "group_pov" => [ :group, ->(dfn, g) { BH::Groups.group_pov(dfn, g) } ],
  "group_cpt" => [ :group, ->(dfn, g) { BH::Groups.group_cpt(dfn, g) } ],
  "group_edu" => [ :group, ->(dfn, g) { BH::Groups.group_edu(dfn, g) } ],
  "group_soap" => [ :group, ->(dfn, g) { BH::Groups.group_soap(dfn, g) } ],
  "group_secondary_providers" => [ :group, ->(dfn, g) { BH::Groups.group_secondary_providers(dfn, g) } ]
}

flows = reads.each_with_object({}) do |(name, (kind, read)), all|
  all[name] = { about: "#{name} of DFN #{OWN}'s #{kind}, asked as DFN #{OWN}", run: -> { read.call(OWN, record(kind)) } }
  all["#{name}_another_patients"] = { about: "#{name} of DFN #{OWN}'s #{kind}, asked as DFN #{OTHER}",
                                      run: -> { read.call(OTHER, record(kind)) } }
end

CAPTURE = {
  rpc: "AMHG GET VISITS", entry_point: "VISITL^AMHGD",
  signed_on_as: "PROFILE,BH (PBH123, the bh_provider test role's published demo pair)",
  access: "PBH123", verify: "PBH123!!",
  setup: lambda { |client|
    RpmsRpc.configure { |cfg| cfg.client = client }
    range = { from: "2000101", to: "5001231" }
    visits = BH.visits(OWN, **range).map { |v| v[:ien] }.sort_by(&:to_i)
    raise "DFN #{OWN} has no BH visits: not a demo image with SEEDBH (openrpms#1267)" if visits.empty?

    screened = visits.find { |v| BH.visit_screenings(OWN, v).any? } || raise("no screened BH visit of DFN #{OWN}")
    got = RpmsRpc::DdrFileman.gets_entry(file: "9002011", iens: "#{visits.first},", fields: ".04;.05;.06;.07;.16;.25", flags: "I")
    ref = got.fetch(:fields).transform_values { |v| v[:internal].to_s }
    today = Array(client.call_rpc("ORWU DT", "NOW")).first.to_s.split(".").first
    case_ien = amhg_saved!(client, "AMHG SAVE CASE MANAGEMENT",
                           "A||MENTAL HEALTH|#{today}|#{client.duz}||#{today}||||Synthetic case|#{OWN}")
    group = amhg_saved!(client, "AMHG SAVE GROUP DATA",
                        "A||#{client.duz}|MENTAL HEALTH|SYNTH BINDING GROUP|#{ref['.25']}|1|#{ref['.07']}|#{ref['.04']}|" \
                        "#{today}.1|#{ref['.05']}|#{ref['.06']}|30||||||#{OWN}*|SYNTH group complaint")
    BINDING.merge!(
      visit: visits.first, screened_visit: screened, pcc_visit: ref.fetch(".16"),
      plan: BH.treatment_plans(OWN, **range).first.fetch(:ien),
      form: BH.suicide_forms(OWN, **range).find { |f| f[:complete] }.fetch(:ien),
      intake: BH::Intake.intake_documents(OWN, program: "MENTAL HEALTH", **range).first.fetch(:ien),
      case: case_ien, group: group
    )
    RpmsRpc.reset!
    BINDING.dup
  },
  note: "Synthetic demo data (openrpms SEEDBH); every flow is a read. Setup files one case (AMHG SAVE CASE MANAGEMENT) " \
        "and one group (AMHG SAVE GROUP DATA) for DFN 990017.",
  flows: flows
}.freeze
