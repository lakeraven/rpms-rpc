# frozen_string_literal: true

require "date"
require "rpms_rpc/bmx_client"
require "rpms_rpc/api/agg"
require "rpms_rpc/api/registration"

# Agg.registration_candidates for a patient on file with an SSN, recorded as
# flows as PROFILE,REG (the front desk clerk test role) on a throwaway
# container: LASTFOURDEMO,UNA is registered with a synthetic SSN (666, an
# area never issued), then the duplicate lookup Registration makes for her
# name and birth date finds her. Synthetic identity only.
Reg = RpmsRpc::Registration
UNA = { name: "LASTFOURDEMO,UNA", dob: Date.new(1904, 4, 4), sex: "F", ssn: "666-55-4321" }.freeze

def register(attrs)
  bmx = RpmsRpc::BmxClient.new(host: "127.0.0.1", port: Integer(ENV.fetch("BMX_PORT", "9101")), timeout: 30)
  bmx.connect
  bmx.authenticate("PREG123", "PREG123!!")
  Reg.hrn_mode = Reg::HRN_MODE_DERIVE
  result = Reg.with_lookup_client(bmx) { Reg.register(attrs) }
  raise "register did not create the patient: #{result.inspect}" unless result[:success]

  result
ensure
  bmx&.disconnect
end

CAPTURE = {
  rpc: "AGG LOOKUP PATIENTS", entry_point: "FND^AGGPTLKP",
  signed_on_as: "PROFILE,REG (PREG123, the front desk clerk test role's published demo pair)",
  access: "PREG123", verify: "PREG123!!", context: "CIAV VUECENTRIC",
  note: "Run on a fresh throwaway container, flows in order: register files a new synthetic patient, and the DFN and " \
        "derived HRN are the ones that container assigned.",
  flows: {
    "register" => { about: "register LASTFOURDEMO,UNA with a synthetic SSN", run: -> { register(UNA) } },
    "candidates" => { about: "Agg.registration_candidates for LASTFOURDEMO,UNA (04/04/1904)",
                      run: -> { RpmsRpc::Agg.registration_candidates(Reg.send(:agg_add_params, UNA)) } }
  }
}.freeze
