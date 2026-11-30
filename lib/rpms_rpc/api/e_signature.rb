# frozen_string_literal: true

require_relative "../shape"
require_relative "../mappings"
require_relative "../xwb_cipher"
require_relative "../valid_signature"
require_relative "../patient_note"

module RpmsRpc
  # Symbolic API for TIU e-signature. Server validates the signature code
  # against the user's stored hash via ORWU VALIDSIG, then the actual
  # sign action goes through TIU SIGN RECORD.
  #
  # Wire contract (verified against the M source + RPC registry, file 8994):
  #
  #   ORWU VALIDSIG            VALIDSIG(ESOK,X)^ORWU
  #     One wire param: the signature code encrypted with the XWB cipher
  #     (server runs $$DECRYP^XUSRB1, compares to ^VA(200,DUZ,20) piece 4).
  #     The user is the session DUZ — never sent as a param.
  #
  #   TIU SIGN RECORD          SIGN(ERR,TIUDA,TIUX)^TIUSRVP
  #     Two wire params: (1) TIUDA — note IEN, (2) TIUX — the signature
  #     code, encrypted with the same XWB cipher. The signer is the
  #     session DUZ; whether that comes out as signature or cosignature
  #     is decided server-side. There is NO action-code param.
  #
  #   TIU WHICH SIGNATURE ACTION   WHATACT(TIUY,TIUDA)^TIUSRVA
  #     One wire param: TIUDA. Returns the string "SIGNATURE" or
  #     "COSIGNATURE" (empty when the session user has no signing role).
  #
  #   ORWOR PKIUSE, ORWOR PKISITE   PKIUSE(RETURN,PRV)^ORWOR, PKISITE^ORWOR
  #     PKIUSE takes the provider (the session's DUZ when none), PKISITE
  #     nothing: whether the provider, and the site, sign controlled-substance
  #     orders with a PKI digital signature (#100.7, IHS EPCS).
  #
  #   TIU DELETE RECORD        DELETE(ERR,TIUDA,TIURSN,OVRRIDE)^TIUSRVP
  #     Signature removal is NOT a TIU SIGN RECORD action code — TIU's
  #     model of retracting a (signed) note is deleting the document.
  #     Wire params: TIUDA, deletion reason, override flag.
  #
  # `user_duz` args are retained across the public Ruby API for caller
  # compatibility (the lakeraven-ehr ESignatureGateway passes them), but the
  # DUZ rides the authenticated broker session and is never sent on the wire.
  #
  # The underlying RPMS layer emits ESIG.ADD / ESIG.DELETE audit events
  # automatically; nothing in this module needs to publish them.
  module ESignature
    extend self
    extend Shape::Declarable

    # WHATACT^TIUSRVA return strings → public API symbols.
    ACTIONS = {
      "SIGNATURE" => :sign,
      "COSIGNATURE" => :cosign
    }.freeze

    # Validate `signature_code` for the session user. `user_duz` is accepted
    # for API compatibility but not sent — the server checks against the
    # session DUZ's stored signature hash.
    def validate(user_duz, signature_code)
      return false if invalid_id?(user_duz) || blank?(signature_code)

      # Same ORWU VALIDSIG call Order.sign_and_release makes. Boolean
      # true is the mapper's "1" or "yes"; the ciphertext stays inside
      # ValidSignature because validate does not send it again.
      ValidSignature.accepted?(ValidSignature.line_for(ValidSignature.encrypt(signature_code)))
    end
    shape :validate, resource: "signatures", verb: "POST", path: "/users/{user_duz}/signatures/validate"

    # Server-side authoritative answer for which signing action the session
    # user may perform on a given note. Returns :sign, :cosign, or nil (no
    # action permitted / no role on this note). `user_duz` is accepted for
    # API compatibility but not sent — WHATACT^TIUSRVA uses the session DUZ.
    #
    #   which_action(dfn, note_ien, user_duz) => :sign, :cosign or nil
    #
    # TIU WHICH SIGNATURE ACTION takes the note alone, so which_action takes
    # the patient too and answers only for a note of that patient
    # (PatientNote, TIU GET ALERT INFO; rpms-rpc#919): nil for a note that is
    # not the patient's, with only that read sent.
    def which_action(dfn, note_ien, user_duz)
      return nil if invalid_id?(dfn) || invalid_id?(note_ien) || invalid_id?(user_duz)
      return nil unless PatientNote.patients?(dfn, note_ien)

      raw = DataMapper.tiu_which_signature_action.fetch_scalar(note_ien.to_s)
      return nil if raw.nil? || raw.to_s.strip.empty?

      ACTIONS[raw.to_s.strip.upcase]
    end
    shape :which_action, resource: "signatures", verb: "GET",
                         path: "/patients/{dfn}/progress-notes/{note_ien}/signatures/which-action"

    # Sign (or cosign) a note. Sends exactly two wire params — the note IEN
    # and the XWB-encrypted signature code. `user_duz` is accepted for API
    # compatibility but not sent; sign-vs-cosign is decided server-side, so
    # `action:` is validated (:sign / :cosign) but also never sent.
    def add(note_ien, user_duz, signature_code, action: :sign)
      unless ACTIONS.value?(action)
        raise ArgumentError, "unknown action: #{action.inspect} — the server " \
                             "decides sign vs cosign; addenda go through a " \
                             "separate TIU RPC, not TIU SIGN RECORD"
      end
      return failure if invalid_id?(note_ien) || invalid_id?(user_duz) || blank?(signature_code)

      raw = DataMapper.tiu_sign_record.fetch_scalar(
        note_ien.to_s, XwbCipher.encrypt(signature_code.to_s)
      )
      result_shape(raw)
    end
    shape :add, resource: "signatures", verb: "POST", path: "/progress-notes/{note_ien}/signatures"

    # Retract a note. TIU has no "remove signature" action — retraction is
    # document deletion via TIU DELETE RECORD (TIUDA, reason, override flag).
    # `user_duz` is accepted for API compatibility but not sent.
    def remove(note_ien, user_duz, reason:, override: false)
      return failure if invalid_id?(note_ien) || invalid_id?(user_duz) || blank?(reason)

      raw = DataMapper.tiu_delete_record.fetch_scalar(
        note_ien.to_s, reason.to_s, override ? "1" : "0"
      )
      result_shape(raw)
    rescue RpmsRpc::Client::FrameTooLongError => e
      # A value the wire would mis-frame is refused before anything is sent
      # (#472); this API's contract is a failure hash, so it says why.
      failure.merge(error: e.message)
    end
    shape :remove, resource: "signatures", verb: "DELETE", path: "/progress-notes/{note_ien}/signatures"

    # Whether a provider signs controlled-substance orders with a PKI
    # digital signature: ORWOR PKIUSE (PKIUSE^ORWOR, PKIUSE(RETURN,PRV) as
    # the IHS EPCS change carries it), in OR CPRS GUI CHART: true when the
    # provider is on the C index of #100.7 and has a certificate thumbprint
    # (NEW PERSON 9999999.2). Without +provider_duz+ the routine asks about
    # the signed-on user.
    def pki_user?(provider_duz = nil)
      return false unless provider_duz.nil? || provider_duz.to_s.match?(/\A[1-9]\d*\z/)

      parameter_flag!("ORWOR PKIUSE", DataMapper.orwor_pki_use.fetch_scalar(*[ provider_duz&.to_s ].compact))
    end
    shape :pki_user?, resource: "signatures", verb: "GET", path: "/signatures/pki-user"

    # Whether PKI digital signatures for controlled-substance orders are on
    # at the site: ORWOR PKISITE (PKISITE^ORWOR, as the IHS EPCS change
    # carries it), in OR CPRS GUI CHART: true when Kernel and Pharmacy carry
    # PKI and the site's #100.7 entry has piece 2 set.
    def pki_site?
      parameter_flag!("ORWOR PKISITE", DataMapper.orwor_pki_site.fetch_scalar)
    end
    shape :pki_site?, resource: "signatures", verb: "GET", path: "/signatures/pki-site"

    private

    # A 0-or-1 parameter read as a boolean: +empty_is_false+ lets an empty
    # reply (a parameter not set) read as false. Anything else raises
    # Client::RpcError.
    def parameter_flag!(rpc, raw, empty_is_false: false)
      text = raw.to_s
      return false if empty_is_false && text.empty?
      raise Client::RpcError, RpmsRpc.sanitize_error("#{rpc} answered #{text.inspect}, neither 0 nor 1") unless %w[0 1].include?(text)

      text == "1"
    end

    def result_shape(raw)
      {
        success: raw.to_s.match?(/\A\d+\z/),
        raw: raw
      }
    end

    def failure
      { success: false, raw: nil }
    end

    def invalid_id?(value)
      value.nil? || value.to_s.strip.empty? || value.to_i <= 0
    end

    def blank?(value)
      value.nil? || value.to_s.strip.empty?
    end
  end
end
