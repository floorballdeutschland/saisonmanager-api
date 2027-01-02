# Mails zum Zweitlizenz- und Tauschantrag im SM (#1063), verschickt über
# GfLicenseRequestNotifier. Mails an eine SBK gehen an das Postfach für
# Zweitlizenz-Anträge ihres Verbands, sonst an dessen SBK-Adresse
# (StateAssociation.second_license_email_for).
class GfLicenseRequestMailer < ApplicationMailer
  KIND_LABELS = { 'second_license' => 'Zweitlizenz-Antrag', 'swap' => 'Tauschantrag Erst-/Zweitlizenz' }.freeze

  # An die Person bzw. die Erziehungsberechtigten: Link zur Bestätigungsseite.
  # Das Token entsteht hier, damit der Klartext nicht in der Job-Warteschlange
  # liegt.
  def person_consent(consent)
    setup(consent.gf_license_request)
    # Auch der Antrag muss noch offen sein: Lag die Mail in der Warteschlange,
    # als er endete, entstünde sonst ein neuer, gültiger Link.
    return if consent.email.blank? || consent.status != 'pending' || !consent.gf_license_request.open?

    # Hinter `#`: Der Browser schickt das Token nicht an den Server (Logs).
    @consent = consent
    @minor = GfLicenseRequestFlow.new(@player, user: nil, ph: {}).minor?
    @url = "#{FrontendUrl.base}/zweitlizenz-bestaetigung##{{ token: consent.issue_token! }.to_query}"
    templated_mail(to: consent.email, placeholders: placeholders.merge(url: @url))
  end

  # An die SBK, die über den Antrag entscheidet (#1087): Der Verein hat das
  # unterschriebene Formular der Person hochgeladen, es wartet auf Bestätigung.
  def form_review(consent, recipient)
    setup(consent.gf_license_request)
    templated_mail(to: recipient, placeholders: placeholders)
  end

  # An den antragstellenden Verein: Formular zurückgewiesen, mit Grund.
  def form_rejected(consent, recipients)
    setup(consent.gf_license_request)
    @reason = consent.document_reject_reason
    templated_mail(to: recipients, placeholders: placeholders.merge(reason: @reason.to_s))
  end

  # An den Verein (Stammverein bzw. Verein der anderen Lizenz).
  def club_consent(consent, recipients)
    setup(consent.gf_license_request)
    @consent = consent
    templated_mail(to: recipients, placeholders: placeholders.merge(club_name: consent.club&.name.to_s))
  end

  # An die SBK eines beteiligten Spielbetriebs, deren Zustimmung aussteht. Beim
  # Zweitlizenz-Antrag entscheidet danach die SBK der neuen Lizenz, beim Tausch
  # führt die letzte Zustimmung ihn aus (Betreff „Zustimmung“, Fund 34).
  def sbk_consent(consent, recipient)
    setup(consent.gf_license_request)
    templated_mail(to: recipient, placeholders: placeholders)
  end

  # An die SBK, die die neue Lizenz erteilt: Alle Zustimmungen liegen vor, der
  # Zweitlizenz-Antrag wartet auf ihre Entscheidung (Fund 17).
  def ready_for_decision(request, recipient)
    setup(request)
    # Direkt zum Antrag in der Lizenzverwaltung der Liga (wie die Antragsliste, Fund 15).
    @decision_url = "#{FrontendUrl.base}/verwaltung/lizenzwesen/verband/liga/#{request.team&.league_id}" \
                    "?spieler=#{request.player_id}"
    templated_mail(to: recipient, placeholders: placeholders.merge(team_name: request.team&.name.to_s))
  end

  # An den antragstellenden Verein und die um Zustimmung gebetenen Vereine,
  # bei Erteilung bzw. Tausch an alle beteiligten Vereine: Antrag beendet
  # (erteilt, abgelehnt, zurückgezogen, getauscht). Endet
  # die neue Lizenz mit, stehen deren Kosten dabei (Fund 33); ist nur der
  # Zweitlizenz-Antrag abgelehnt, die nächsten Schritte.
  def request_closed(request, recipients)
    setup(request)
    @fee_text, @express_waived = closing_costs(request)
    @awaiting_correction = request.awaiting_correction?
    templated_mail(to: recipients, placeholders: placeholders.merge(status: @status_label))
  end

  private

  def setup(request)
    @request = request
    @player = request.player
    @kind_label = KIND_LABELS[request.kind]
    @status_label = GfLicenseRequest::STATUS_LABELS[request.status]
    @requests_url = "#{FrontendUrl.base}/verwaltung/zweitlizenz-antraege"
  end

  # „kostenfrei“/„kostenpflichtig“ und ob der Express-Zuschlag entfällt, aus dem
  # jüngsten Verlaufseintrag der neuen Lizenz (wie der Verlauf im Profil).
  def closing_costs(request)
    return [nil, false] unless request.second_license? && %w[rejected withdrawn].include?(request.status)

    entry = LicenseEffectiveStatus.current_entry(@player&.license_by_id(request.license_id))
    return [nil, false] unless entry && [License::DENIED, License::WITHDRAWN].include?(entry['license_status_id'].to_i)

    free = entry['license_status_id'].to_i == License::DENIED && entry[License::FREE_REJECTION_KEY] == true
    [free ? 'kostenfrei' : 'kostenpflichtig', entry[License::EXPRESS_WAIVED_KEY] == true]
  end

  def placeholders
    { player_name: "#{@player.first_name} #{@player.last_name}", kind: @kind_label }
  end
end
