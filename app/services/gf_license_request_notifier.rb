# Mails zum Zweitlizenz- und Tauschantrag (#1063): Zustimmungen anfragen und
# den antragstellenden Verein über das Ende informieren.
class GfLicenseRequestNotifier
  # Mails erst nach dem Commit der äußersten Transaktion, ohne Transaktion
  # sofort: Ein Rollback verschickt dann nichts (Review 23.12.2026).
  def self.after_commit(&)
    ActiveRecord.after_all_transactions_commit(&)
  end

  def self.created(request)
    remember_express(request)
    request.consents.each { |consent| ask(consent) unless consent.party == 'game_operation' }
    ask_sbks(request)
    express_ready(request)
    ready_for_decision(request)
  end

  def self.after_consent(request)
    if request.open?
      ask_second_guardian(request)
      ask_sbks(request)
      express_ready(request)
      ready_for_decision(request)
    else
      closed(request)
    end
  end

  # Expresslizenz beim Zweitlizenz-Antrag: Die Liga, deren Verband die
  # Eilbearbeitung leistet, beim Antrag merken (das Expressfenster kann sich
  # bis zu den Zustimmungen schließen) ...
  def self.remember_express(request)
    # Frisch laden: Die Zuordnung hält den Spieler von vor dem Speichern.
    return if request.data['express_league_id']

    license = Player.find_by(id: request.player_id)&.license_by_id(request.license_id)
    return unless request.second_license? && license && license['express'].present?

    league = Team.find_by(id: license['team_id'])&.express_license_league
    request.update_columns(data: request.data.merge('express_league_id' => league.id)) if league
  end

  # ... und die SBK erst benachrichtigen, wenn der Antrag bei ihr liegt (alle
  # Zustimmungen da), einmal.
  def self.express_ready(request, converted: false)
    league_id = request.data['express_league_id']
    return unless league_id && (converted || request.status == 'ready') && !request.data['express_notified']

    player = Player.find_by(id: request.player_id)
    license = player&.license_by_id(request.license_id)
    team = Team.find_by(id: license&.dig('team_id'))
    league = League.find_by(id: league_id)
    PlayerMailer.express_license_requested(player, team, league).deliver_later if team && league
    request.update_columns(data: request.data.merge('express_notified' => true))
  end

  # Wird ein Zweitlizenz-Antrag zum normalen Lizenzantrag (die bestehende
  # Lizenz endete), liegt er ab jetzt bei der SBK: Eine noch zurückgehaltene
  # Express-Mail geht dann raus.
  def self.express_on_convert(request)
    license = Player.find_by(id: request.player_id)&.license_by_id(request.license_id)
    return unless license && license['express'].present? &&
                  LicenseEffectiveStatus.base_status_id(license) == License::REQUESTED

    express_ready(request, converted: true)
  end

  # Zweitlizenz-Antrag mit allen Zustimmungen: Die SBK, die die neue Lizenz
  # erteilt, erfährt einmal, dass er bei ihr liegt (Fund 17, Staging-Test
  # 28.12.2026). Merker `ready_notified`. Ging eben schon die Express-Mail an
  # dieselbe Adresse, genügt die.
  def self.ready_for_decision(request)
    return unless request.second_license? && request.status == 'ready' && !request.data['ready_notified']

    recipient = decision_sbk_email(request)
    express_league = request.data['express_notified'] && League.find_by(id: request.data['express_league_id'])
    unless express_league&.state_association&.effective_sbk_email == recipient
      GfLicenseRequestMailer.ready_for_decision(request, recipient).deliver_later
    end
    request.update_columns(data: request.data.merge('ready_notified' => true))
  end

  # SBK des Spielbetriebs der neuen Lizenz (Liga der Hauptrunde), an das Postfach
  # für Zweitlizenz-Anträge, wenn der Verband eines eingetragen hat. Ohne
  # hinterlegte Adresse geht es wie überall an die SBK FD, sonst läge der Antrag
  # unbemerkt.
  def self.decision_sbk_email(request)
    StateAssociation.second_license_email_for(request.team&.main_round_league&.state_association)
  end

  # Abschluss an den antragstellenden Verein; bei Erteilung bzw. Tausch an alle
  # beteiligten Vereine (Fund 9, Staging-Test 28.12.2026): Auch Stammverein und
  # Verein der anderen Lizenz müssen von der neuen Zuordnung erfahren. Endet der
  # Antrag anders, zusätzlich an jeden Verein, der um Zustimmung gebeten wurde
  # (Fund 36, Nachtest 30.12.2026): Seine Anfrage hat sich damit erledigt. Wer
  # nie angeschrieben wurde, bekommt weiter nichts.
  def self.closed(request)
    club_ids = if request.status == 'approved'
                 request.involved_club_ids
               else
                 [request.requesting_club_id] + asked_club_ids(request)
               end
    to = Club.where(id: club_ids.compact).flat_map { |club| Array(club.notification_emails) }.compact_blank.uniq
    GfLicenseRequestMailer.request_closed(request, to).deliver_later if to.any?
  end

  def self.asked_club_ids(request)
    request.consents.where(party: %w[home_club other_club]).where.not(last_sent_at: nil).pluck(:club_id)
  end

  # Anfrage an die Partei der Zustimmung; `to` ersetzt die hinterlegte Adresse
  # („Erneut senden“ mit geänderter Adresse). Vermerkt Zeitpunkt und Empfänger.
  # true, wenn eine Mail eingereiht wurde.
  def self.ask(consent, to: nil)
    case consent.party
    when 'person', 'second_guardian'
      consent.update_columns(email: to) if to.present?
      return false if consent.email.blank?

      GfLicenseRequestMailer.person_consent(consent).deliver_later
      consent.mark_sent!(consent.email)
    when 'home_club', 'other_club'
      recipients = to.present? ? [to] : Array(consent.club&.notification_emails).compact_blank
      return false if recipients.empty?

      GfLicenseRequestMailer.club_consent(consent, recipients).deliver_later
      consent.mark_sent!(recipients)
    when 'game_operation'
      recipient = to.presence || StateAssociation.second_license_email_for(consent.game_operation&.state_association)

      GfLicenseRequestMailer.sbk_consent(consent, recipient).deliver_later
      consent.mark_sent!(recipient)
    else
      return false
    end
    true
  end

  # Zweite sorgeberechtigte Person (#1087): eigener Link, sobald die erste sie
  # angegeben hat.
  def self.ask_second_guardian(request)
    request.consents.each do |c|
      ask(c) if c.party == 'second_guardian' && c.status == 'pending' && c.last_sent_at.nil?
    end
  end

  # Hochgeladenes Formular (#1087): an die SBK, die es bestätigt ...
  def self.form_review(consent)
    recipient = StateAssociation.second_license_email_for(GfConsentForm.authority(consent.gf_license_request)&.state_association)
    GfLicenseRequestMailer.form_review(consent, recipient).deliver_later
  end

  # ... und zurück an den antragstellenden Verein, wenn sie es zurückweist.
  def self.form_rejected(consent)
    to = Array(Club.find_by(id: consent.gf_license_request.requesting_club_id)&.notification_emails).compact_blank
    GfLicenseRequestMailer.form_rejected(consent, to).deliver_later if to.any?
  end

  # Die SBKs erst fragen, wenn Person und Vereine zugestimmt haben; je
  # Zustimmung nur einmal (Merker in data).
  def self.ask_sbks(request)
    return unless request.open? && request.club_consents_complete?

    asked = Array(request.data['sbk_asked'])
    request.consents.select { |c| c.party == 'game_operation' && c.status == 'pending' }.each do |consent|
      next if asked.include?(consent.id)

      asked << consent.id if ask(consent)
    end
    request.update_columns(data: request.data.merge('sbk_asked' => asked))
  end
end
