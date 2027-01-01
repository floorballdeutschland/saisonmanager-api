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

  # `version`: document_uploaded_at des Formulars, das die entscheidende Person
  # vor sich hatte. Liegt inzwischen ein anderes vor, gilt die Entscheidung nicht.
  def initialize(consent, user:, ph:, version:)
    @consent = consent
    @version = version
    @request = consent.gf_license_request
    @user = user
    @ph = ph
  end

  # Beim Tausch kann die bestätigende SBK im selben Schritt für ihren
  # Spielbetrieb zustimmen, wenn sonst nur noch SBKs fehlen: deren Zustimmung
  # oder nil (Staging-Test 01.01.2027). Nur die der zuständigen SBK, auch bei
  # Admin und FD; die andere SBK entscheidet selbst.
  def self.own_swap_consent(consent, request)
    return nil unless request.swap?
    return nil unless request.consents.all? { |c| c.party == 'game_operation' || c.id == consent.id || c.status == 'given' }

    go_id = authority(request)&.id
    request.consents.find { |c| c.party == 'game_operation' && c.status == 'pending' && c.game_operation_id == go_id }
  end

  # Bestätigen: Erst jetzt gilt die Zustimmung. `with_swap` stimmt zugleich dem
  # Tausch zu; beides gilt ganz oder gar nicht. Absagetext oder nil.
  def accept!(with_swap: false)
    with_current_form do
      @consent.assign_attributes(document_status: 'accepted', **reviewed)
      own = self.class.own_swap_consent(@consent, @request) if with_swap
      next CHANGED if with_swap && own.nil?

      flow = GfLicenseRequestFlow.new(@request.player, user: @user, ph: @ph)
      flow.decide_consent!(@consent, true, via: 'upload', notify: own.nil?) || (own && flow.decide_consent!(own, true))
    end
  end

  # Zurückweisen: Datei und Angaben gehen weg, die Zustimmung bleibt offen, der
  # Verein kann neu hochladen. Absagetext oder nil.
  def reject!(reason)
    reason = reason.to_s.strip
    return 'Bitte einen Grund angeben.' if reason.empty?

    with_current_form do
      @consent.update!(document_status: 'rejected', document_reject_reason: reason, signer_name: nil,
                       second_signer_name: nil, custody: nil, **reviewed)
      GfLicenseRequestNotifier.after_commit do
        @consent.document.purge
        GfLicenseRequestNotifier.form_rejected(@consent)
      end
      nil
    end
  end

  private

  # Unter Sperre (Person, Antrag, Zustimmung) und nur für das gesehene Formular.
  # Der Block gibt einen Absagetext oder nil zurück; bei Absage bleibt alles.
  def with_current_form
    error = nil
    ActiveRecord::Base.transaction do
      @request.player.lock!
      @request.lock!
      @consent.lock!
      error = current_form? ? yield : CHANGED
      raise ActiveRecord::Rollback if error
    end
    error
  end

  def current_form?
    @request.open? && @consent.status == 'pending' && @consent.document_pending? && @consent.document.attached? &&
      @version.present? && @version == @consent.document_version
  end

  def reviewed
    { document_reviewed_at: Time.current, document_reviewed_by: @user&.id }
  end
end
