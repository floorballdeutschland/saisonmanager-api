# Mails zum Zweitlizenz- und Tauschantrag im SM (#1063), verschickt über
# GfLicenseRequestNotifier. Keine Mail an lizenzdokumente@: FD ist nur
# beteiligt, wo die SBK FD selbst zustimmt oder entscheidet.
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
    @url = "#{FrontendUrl.base}/zweitlizenz-bestaetigung##{{ token: consent.issue_token! }.to_query}"
    templated_mail(to: consent.email, placeholders: placeholders.merge(url: @url))
  end

  # An den Verein (Stammverein bzw. Verein der anderen Lizenz).
  def club_consent(consent, recipients)
    setup(consent.gf_license_request)
    @consent = consent
    templated_mail(to: recipients, placeholders: placeholders.merge(club_name: consent.club&.name.to_s))
  end

  # An die SBK, deren Zustimmung bzw. Entscheidung aussteht.
  def sbk_consent(consent, recipient)
    setup(consent.gf_license_request)
    templated_mail(to: recipient, placeholders: placeholders)
  end

  # An den antragstellenden Verein: Antrag beendet (erteilt, abgelehnt,
  # zurückgezogen, getauscht).
  def request_closed(request, recipients)
    setup(request)
    templated_mail(to: recipients, placeholders: placeholders.merge(status: @status_label))
  end

  private

  def setup(request)
    @request = request
    @player = request.player
    @kind_label = KIND_LABELS[request.kind]
    @status_label = GfLicenseRequest::STATUS_LABELS[request.status]
  end

  def placeholders
    { player_name: "#{@player.first_name} #{@player.last_name}", kind: @kind_label }
  end
end
