# frozen_string_literal: true

require_relative "../data_mapper"

# RPCs the openrpms build adds where stock RPMS registers none (openrpms
# docs/DEVIATIONS.md, class addition), each in a context of its own.
module RpmsRpc
  module Mappings
    # LKR FIELD AUDIT: RPC^LKRFAUD(RESULT,FILE,IEN), FileMan's audit trail of
    # one entry (RpmsRpc::Audit). Context LKR FIELD AUDIT holds only it.
    DataMapper.define(:field_audit) do |m|
      m.rpc "LKR FIELD AUDIT"
      m.context "LKR FIELD AUDIT"
    end
  end
end
