# frozen_string_literal: true

require "rpms_rpc/api/immunization"
require "rpms_rpc/api/encounter"
require "rpms_rpc/api/ddr_fileman"
require "rpms_rpc/fileman_date_parser"

# The conversations Immunization.record has with the build, recorded as flows
# as the medical assistant test role on the demo image, on one ambulatory
# visit and one lot that setup files for DEMO,PATIENT TWO (DFN 99902), as
# test/live/immunization_record_live_test.rb does: a dose recorded with its
# lot, site and volume, the same vaccine again that day, a site and a volume
# V IMMUNIZATION refuses, a visit that does not exist, and the history read
# back. rpms-rpc#962.
SET_I = RpmsRpc::Immunization
SET_DFN = 99_902        # DEMO,PATIENT TWO
SET_VACCINE = 243       # IMMUNIZATION: Influenza, split virus, trivalent, injectable, preservative (CVX 141)
SET_STATE = {}

def set_record(**overrides)
  SET_I.record(dfn: SET_DFN, visit_ien: SET_STATE.fetch(:visit), vaccine_ien: SET_VACCINE,
    lot: SET_STATE.fetch(:lot), site: "LDI", volume: "0.5", **overrides)
end

CAPTURE = {
  rpc: "BGOVIMM SET", entry_point: "SET^BGOVIMM",
  signed_on_as: "PROFILE,MA (PMA123, the medical assistant test role's published demo pair)",
  access: "PMA123", verify: "PMA123!!", context: "CIAV VUECENTRIC",
  setup: lambda { |client|
    RpmsRpc.configure { |cfg| cfg.client = client }
    now = RpmsRpc::FilemanDateParser.parse_datetime(Array(client.call_rpc("ORWU DT", "NOW")).first.to_s)
    at = RpmsRpc::FilemanDateParser.format_datetime(now - (400 * 86_400))
    visit = RpmsRpc::Encounter.create(SET_DFN, location_ien: 6, datetime: at, service_category: "A", create: 1)
    raise "Encounter.create answered #{visit.inspect}" unless visit && visit[:success]

    rows = { ".01" => "CAPTURE-962", ".02" => "100", ".03" => "0", ".04" => SET_VACCINE.to_s,
             ".09" => "3271231", ".13" => "v" }.map { |field, value| { file: "9999999.41", field: field, iens: "+1,", value: value } }
    filed = RpmsRpc::DdrFileman.filer(mode: "ADD", rows: rows)
    raise "DDR FILER could not file a lot: #{filed.inspect}" unless filed && filed[:success]

    SET_STATE.merge!(visit: visit[:visit_ien], lot: filed[:iens].fetch(1).to_i)
    RpmsRpc.reset!
    SET_STATE.dup
  },
  note: "Run on a throwaway container. Setup opens an ambulatory visit for DFN 99902 400 days before the " \
        "server's today (Encounter.create) and files lot CAPTURE-962 for vaccine 243 (DDR FILER); the flows " \
        "run in this order on that visit. Synthetic patient and lot only.",
  flows: {
    "record" => { about: "record: vaccine 243, the lot, site LDI, 0.5 mL, as the signed-on user",
                  run: -> { set_record } },
    "record_same_day" => { about: "record: the same vaccine on the same visit again",
                           run: -> { set_record } },
    "record_invalid_site" => { about: "record: a site V IMMUNIZATION's INJECTION SITE refuses (nothing sent to BGOVIMM SET)",
                               run: -> { set_record(site: "LEFT ARM") } },
    "record_invalid_volume" => { about: "record: a volume V IMMUNIZATION's VOLUME refuses (nothing sent to BGOVIMM SET)",
                                 run: -> { set_record(volume: "abc") } },
    "record_no_visit" => { about: "record: a visit IEN no VISIT entry has",
                           run: -> { set_record(visit_ien: 999_999_999) } },
    "for_patient" => { about: "for_patient(99902): the dose read back",
                       run: -> { SET_I.for_patient(SET_DFN) } }
  }
}.freeze
