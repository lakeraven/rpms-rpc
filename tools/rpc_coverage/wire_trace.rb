# frozen_string_literal: true

require "rpms_rpc/cia_client"

# rpc:live's record of every wire call the API makes, with the shape of its reply (rpms-rpc#270).
# Prepended to RpmsRpc::CiaClient by live_runner.rb.
#
# Verdicts come from the WIRE, not from the API's return value: an API method may rescue or
# reshape what the client raised, so its return value alone cannot say what the broker answered.
# Each raw reply is read through the client's own reply grammar, RpmsRpc::CiaClient.reply_shape
# (rpms-rpc#1035): data, error (the \x01 flag, a late \x01 after the data ack, or an M error the read wrote
# as data), no data (SNDEOD), or malformed (a byte after the sequence echo that is no flag). There is
# no second copy of the rules.
#
# The trace wraps the client's two raw reads, call_rpc_raw and call_rpc_global_array_raw, so it records
# each reply before the client reads it. A reply the client then raises is recorded like any other: the
# global-array path raises a \x01 error inside call_rpc_global_array, and recording there missed it, so
# AMHG GET HEALTH SUMMARY's error never reached the evidence (rpms-rpc#957).
#
# A transport error (a timeout, a dropped connection) is logged on BOTH call paths and re-raised.
# The global-array path (AMHG, AGG, BSDX) did not log one before #335, so a read that timed out
# left no evidence at all, and a programmer run could not show it was a permission gap.
module RpcCoverage
  module WireTrace
    TRANSPORT_ERRORS = [ IOError, SystemCallError ].freeze

    def self.log = (@log ||= [])

    # [kind, detail]: the reply's shape, with the body's size, the error's text or the stray byte.
    def self.classify(raw)
      shape, bytes = RpmsRpc::CiaClient.reply_shape(raw)
      case shape
      when :data then [ :data, bytes.bytesize ]
      when :error then [ :error, bytes.gsub(/[^\x20-\x7e]/n, " ").strip[0, 160] ]
      when :no_data then [ :no_data, 0 ]
      else [ :malformed, format("flag byte 0x%02x is not a CIA reply flag", bytes.getbyte(0)) ]
      end
    end

    def self.transport_error?(error)
      error.is_a?(RpmsRpc::Client::ConnectionError) || TRANSPORT_ERRORS.any? { |k| error.is_a?(k) }
    end

    def self.record(rpc_name, raw)
      kind, detail = classify(raw)
      log << { rpc: rpc_name, reply: kind, detail: detail }
      raw
    end

    def self.record_transport_error(rpc_name, error)
      log << { rpc: rpc_name, reply: :transport_error, detail: "#{error.class}: #{error.message}"[0, 160] }
    end

    # The raw reply the block reads, recorded; or the transport error it raised, recorded and re-raised.
    def self.trace(rpc_name)
      record(rpc_name, yield)
    rescue StandardError => e
      record_transport_error(rpc_name, e) if transport_error?(e)
      raise
    end

    def call_rpc_raw(rpc_name, *params)
      WireTrace.trace(rpc_name) { super }
    end

    def call_rpc_global_array_raw(rpc_name, *params)
      WireTrace.trace(rpc_name) { super }
    end
  end
end
