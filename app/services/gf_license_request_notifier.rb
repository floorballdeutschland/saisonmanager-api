# Mails zum Zweitlizenz- und Tauschantrag (#1063): Zustimmungen anfragen und
# den antragstellenden Verein über das Ende informieren.
class GfLicenseRequestNotifier
  def self.created(request)
    request.consents.each { |consent| ask(consent) unless consent.party == 'game_operation' }
    ask_sbks(request)
  end

  def self.after_consent(request)
    if request.open?
      ask_sbks(request)
    else
      closed(request)
    end
  end

  def self.closed(request)
    to = Array(Club.find_by(id: request.requesting_club_id)&.notification_emails).compact_blank
    GfLicenseRequestMailer.request_closed(request, to).deliver_later if to.any?
  end

  def self.ask(consent)
    case consent.party
    when 'person'
      GfLicenseRequestMailer.person_consent(consent).deliver_later if consent.email.present?
    when 'home_club', 'other_club'
      to = Array(consent.club&.notification_emails).compact_blank
      GfLicenseRequestMailer.club_consent(consent, to).deliver_later if to.any?
    when 'game_operation'
      to = consent.game_operation&.state_association&.effective_sbk_email
      GfLicenseRequestMailer.sbk_consent(consent, to).deliver_later if to.present?
    end
  end

  # Die SBKs erst fragen, wenn Person und Vereine zugestimmt haben; je
  # Zustimmung nur einmal (Merker in data).
  def self.ask_sbks(request)
    return unless request.open? && request.club_consents_complete?

    asked = Array(request.data['sbk_asked'])
    request.consents.select { |c| c.party == 'game_operation' && c.status == 'pending' }.each do |consent|
      next if asked.include?(consent.id)

      ask(consent)
      asked << consent.id
    end
    request.update_columns(data: request.data.merge('sbk_asked' => asked))
  end
end
