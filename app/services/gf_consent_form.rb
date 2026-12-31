# Unterschriebenes Formular als Notweg ohne Mail-Adresse (#1087): Der
# antragstellende Verein lädt es hoch, die Zustimmung bleibt ausstehend, bis die
# zuständige SBK oder der Admin es bestätigt. Geprüft wird auf Plausibilität:
# richtiges Formular, richtiger Antrag, Namen und Unterschriften vorhanden.
class GfConsentForm
  CHANGED = 'Das Formular liegt nicht mehr zur Bestätigung vor. Bitte die Seite neu laden.'.freeze

  # Spielbetrieb, dessen SBK bestätigt: der der neuen Lizenz, beim Tausch der
  # mit der höheren Ligaklasse (GfRoleAuthority).
  def self.authority(request)
    return GfRoleAuthority.for_teams(request.team, request.existing_team)&.game_operation if request.swap?

    request.team&.main_round_league&.game_operation
  end

  def self.reviewer?(ph, request)
    return true if ph[:admin].present?

    sbk = Array(ph[:sbk]).flatten.map(&:to_i)
    return false if sbk.empty?

    sbk.include?(0) || sbk.include?(authority(request)&.id)
  end

  def initialize(consent, user:, ph:)
    @consent = consent
    @request = consent.gf_license_request
    @user = user
    @ph = ph
  end

  # Bestätigen: Erst jetzt gilt die Zustimmung. Absagetext oder nil.
  def accept!
    @consent.assign_attributes(document_status: 'accepted', **reviewed)
    GfLicenseRequestFlow.new(@request.player, user: @user, ph: @ph).decide_consent!(@consent, true, via: 'upload')
  end

  # Zurückweisen: Datei und Angaben gehen weg, die Zustimmung bleibt offen, der
  # Verein kann neu hochladen. Absagetext oder nil.
  def reject!(reason)
    reason = reason.to_s.strip
    return 'Bitte einen Grund angeben.' if reason.empty?

    error = nil
    ActiveRecord::Base.transaction do
      @request.player.lock!
      @request.lock!
      @consent.lock!
      unless @request.open? && @consent.status == 'pending' && @consent.document_status == 'pending'
        error = CHANGED
        next
      end

      @consent.update!(document_status: 'rejected', document_reject_reason: reason, signer_name: nil,
                       second_signer_name: nil, custody: nil, **reviewed)
      GfLicenseRequestNotifier.after_commit do
        @consent.document.purge
        GfLicenseRequestNotifier.form_rejected(@consent)
      end
    end
    error
  end

  private

  def reviewed
    { document_reviewed_at: Time.current, document_reviewed_by: @user&.id }
  end
end
