# Abläufe des Zweitlizenz- und Tauschantrags im SM (#1063): Vorabprüfung,
# Anlegen mit Zustimmungen, Zustimmen/Ablehnen, Tausch ausführen, Rückzug.
#
# Fachliche Absagen sind Texte (→ 422), nie Ausnahmen.
class GfLicenseRequestFlow
  attr_reader :player, :user, :ph

  def initialize(player, user:, ph:)
    @player = player
    @user = user
    @ph = ph || {}
  end

  def admin?
    ph[:admin].present?
  end

  # Kopien, Ausnahmen der FD-Administration und vergangene Saisons: Dort gelten
  # die GF-Regeln nicht (wie GfRoleAssignment#competition_context). Beim
  # erneuten Beantragen entsteht weder ein Antrag noch eine Absage.
  def rules_exempt?(license)
    return false unless license.is_a?(Hash)
    return true if player.gf_copy?(license) || player.gf_exception?(license)

    license['season_id'].blank? || license['season_id'].to_i < Setting.current_season_id.to_i
  end

  # --- Zweitlizenz-Antrag ------------------------------------------------------

  # Wettbewerb einer Mannschaft als [season_id, female] oder nil.
  def self.competition_key(team, season_id)
    league = team&.league
    return nil unless league&.gf_league_competition?

    [season_id.to_i, league.female ? true : false]
  end

  # Bestehende GF-Ligalizenz (erteilt oder beantragt) im Wettbewerb an einem
  # anderen Team, oder nil (dann ist es ein normaler Antrag).
  def existing_license(team, season_id)
    key = self.class.competition_key(team, season_id)
    return nil unless key

    others = player.gf_league_licenses(*key, statuses: License::ACTIVE_STATUSES).reject { |l| l['team_id'].to_i == team.id }
    # Eine Lizenz mit abgelehntem Zweitlizenz-Antrag ist keine bestehende.
    others.find { |l| GfLicenseRequest.refused_for(player.id, l).nil? }
  end

  # Angaben für das Antragsformular (Vorabprüfung). `team` ist das Team, an
  # dem der Antrag entsteht (Hauptrunde).
  def precheck(team, season_id, guardian_email: nil)
    existing = existing_license(team, season_id)
    return { second_license: false } unless existing

    existing_team = player.gf_team_of(existing)
    third = third_license_reason(team, season_id)
    {
      second_license: true,
      # Dritte GF-Lizenz (Fund 27): kein Zweitlizenz-Antrag, auch keine
      # Übersteuerung; die Ausnahme erteilt der Admin beim Erteilen.
      third_license: third.present?,
      # Adresse der Person bzw. der Erziehungsberechtigten hinterlegt (Fund 3);
      # die Kontaktadresse eines beteiligten Vereins zählt nicht.
      person_email_on_file: person_email(guardian_email, consent_club_ids(team, existing_team)).present?,
      person_minor: minor?,
      existing: { license_id: Player.license_entry_id(existing), team_id: existing_team&.id,
                  team_name: existing_team&.name, league_name: existing_team&.league&.name,
                  status_id: player.gf_base_status(existing),
                  status: License::NAMES[player.gf_base_status(existing)] },
      blocked: third ? [third] : blocked_reasons(team, existing, season_id),
      consents: planned_consents(team, existing_team, guardian_email).map { |c| GfLicenseConsent.new(c).label },
      open_requests: open_requests_hint(team, existing_team, season_id),
      deadline: request_deadline(team, season_id).first&.iso8601,
      # Der Admin darf die Sperren mit Begründung übergehen (`gf_override_reason`).
      override_allowed: admin? && third.nil?
    }
  end

  # Hat die Person im Wettbewerb an anderen Teams schon zwei erteilte
  # GF-Lizenzen, ist die neue eine dritte (Fund 27): kein Zweitlizenz-Antrag.
  # Absagetext oder nil.
  def third_license_reason(team, season_id)
    key = self.class.competition_key(team, season_id)
    return nil unless key

    approved = player.gf_league_licenses(*key).reject { |l| l['team_id'].to_i == team.id }
    return nil if approved.size < 2

    names = approved.first(2).map { |l| player.gf_team_of(l)&.name || '?' }
    "Die Person hat bereits zwei erteilte GF-Lizenzen (#{names.join(' / ')}). Eine weitere ist nicht zulässig; " \
      'eine Ausnahme erteilt nur die FD-Administration.'
  end

  # `measured_on`: Tag, an dem die Frist gemessen wird (Vorgabe heute; beim
  # erneuten Beantragen die erste Beantragung).
  def blocked_reasons(team, existing, season_id, exclude_request_id: nil, measured_on: nil)
    season_id, female = self.class.competition_key(team, season_id)
    existing_team = player.gf_team_of(existing)
    reasons = [deadline_reason(season_id, team:, measured_on:)].compact
    open = GfLicenseRequest.second_licenses.open.where(player_id: player.id, season_id:, female:)
    open = open.where.not(id: exclude_request_id) if exclude_request_id
    reasons << 'Für diese Person ist im Wettbewerb bereits ein Zweitlizenz-Antrag offen.' if open.exists?
    reasons.concat(pair_reasons(team, existing_team, season_id, female))
    reasons.concat(quota_reasons(team, existing_team, season_id))
    reasons
  end

  # Frist für Zweitlizenz-Anträge (§ 6.5), gemessen am Tag `measured_on`
  # (Vorgabe heute). Absagetext oder nil.
  # Die Fundstelle nur einmal (Fund 13, Staging-Test 28.12.2026). `team`: die
  # Mannschaft der beantragten Lizenz.
  def deadline_reason(season_id, team:, measured_on: nil)
    deadline, source = request_deadline(team, season_id)
    return nil unless deadline && (measured_on || Setting.berlin_today) > deadline

    "Die Frist für Zweitlizenz-Anträge ist am #{deadline.strftime('%d.%m.%Y')} abgelaufen (#{source})."
  end

  # Frist für die beantragte Lizenz samt Fundstelle: bundesweit § 6.5 LZO, in
  # Ligen eines Landesverbands dessen eigene, wenn sie früher endet (SBK Ost:
  # 15.01.). Verlängern kann ein Verband die bundesweite Frist nicht.
  def request_deadline(team, season_id)
    national = [Setting.deadline_in_season('second_license_request_end', season_id), '§ 6.5 LZO']
    go = team&.main_round_team&.league&.game_operation
    month_day = go && !go.national? && go.state_association&.effective_second_license_deadline
    own = month_day.presence && Setting.month_day_in_season(month_day, season_id)
    return national unless own && (national.first.nil? || own < national.first)

    [own, 'Ordnung des Landesverbands']
  end

  def quota_reasons(team, existing_team, season_id)
    teams = [team, existing_team].compact.map(&:main_round_team).uniq(&:id)
    reasons = []
    if GfQuota.u19_eligible?(player, season_id) &&
       teams.any? { |t| (rules = GfQuota.rules_for(t)) && !rules.u19_second_allowed }
      reasons << 'Eine Zweitlizenz für U19-Spielberechtigte ist in einem der beteiligten Spielbetriebe ' \
                 'nicht erlaubt.'
    end
    reasons << GfAssociationRules.new(teams).age_reason(player, season_id)
    reasons.compact!
    teams.each do |t|
      reasons.concat(GfQuota.new(t, season_id:).blocked_reasons(player, teams.map(&:id)))
    end
    reasons
  end

  # Legt den Antrag an und markiert die neue Lizenz (im Speicher; der Aufrufer
  # speichert den Spieler). Gibt den Antrag zurück, nil, wenn im Wettbewerb
  # schon einer offen ist (eindeutiger Index).
  # `consent_form`: Notweg ohne Mail-Adresse, der Verein lädt das
  # unterschriebene Formular hoch und die SBK bestätigt es (#1087).
  def create_second_license_request!(license, team, existing, role, guardian_email: nil, explicit_email: nil,
                                     consent_form: false)
    season_id, female = self.class.competition_key(team, license['season_id'] || license[:season_id])
    existing_team = player.gf_team_of(existing)
    request = create_unique_request(
      kind: 'second_license', player_id: player.id, season_id:, female:,
      license_id: (license['id'] || license[:id]).to_s, team_id: team.main_round_team.id,
      existing_license_id: Player.license_entry_id(existing).to_s, existing_team_id: existing_team&.main_round_team&.id,
      requested_role: role, requesting_club_id: team.club_id, requested_by: user&.id
    )
    return nil unless request

    consents = planned_consents(team, existing_team, guardian_email, explicit_email:, consent_form:)
    consents.each { |attrs| request.consents.create!(attrs) }
    request.refresh_status!
    license[GfLicenseRequest::LICENSE_KEY] = request.id
    request
  end

  # Adresse, an die die Anfrage an die Person ginge (Fund 3): angegebene
  # Adresse, sonst die hinterlegte; die Kontaktadresse eines beteiligten
  # Vereins nie. nil = keine Adresse, dann nur über das Formular (#1087).
  def planned_person_email(team, existing_team, guardian_email, explicit_email = nil)
    person_email(guardian_email, consent_club_ids(team, existing_team), explicit: explicit_email)
  end

  # Angegebene Adresse der Person (Fund 3): Absagetext, wenn sie die
  # Kontaktadresse eines beteiligten Vereins ist, sonst nil.
  def person_email_refusal(explicit_email, team, existing_team)
    email = explicit_email.to_s.strip.presence
    return nil unless email && GfClubAddresses.new(consent_club_ids(team, existing_team)).contact?(email)

    'Die angegebene Adresse ist eine Kontaktadresse des Vereins, nicht die der Person bzw. der ' \
      'Erziehungsberechtigten. Bitte deren Adresse angeben oder das Formular verwenden.'
  end

  # --- Tauschantrag ------------------------------------------------------------

  def swap_blocked_reason(license, requesting_team)
    key = player.gf_competition_key(license)
    pair = key && player.gf_active_pair(*key)
    return 'Zu dieser Lizenz besteht keine Kombination aus Erst- und Zweitlizenz.' unless pair&.includes_license?(Player.license_entry_id(license))

    season_id, female = key
    unless [pair.erst_team_id, pair.zweit_team_id].include?(requesting_team&.id)
      return 'Den Tausch beantragt ein Verein einer der beiden Mannschaften.'
    end

    swap_end = Setting.deadline_in_season('gf_role_swap_end', season_id)
    if swap_end && Setting.berlin_today > swap_end
      return "Die Tauschfrist ist abgelaufen (#{Setting.deadline_label('gf_role_swap_end')})."
    end
    if player.gf_swap_count(season_id, female) >= PlayerGfRoles::GF_ROLE_SWAP_LIMIT
      return 'Die Erst-/Zweitlizenz-Zuordnung wurde in dieser Saison bereits getauscht (§ 6.5.a LZO).'
    end
    if GfLicenseRequest.swaps.open.exists?(player_id: player.id, season_id:, female:)
      return 'Für diese Person ist bereits ein Tauschantrag offen.'
    end

    GfAssociationRules.new(Team.where(id: [pair.erst_team_id, pair.zweit_team_id])).swap_reason
  end

  def create_swap_request!(license, requesting_team, guardian_email: nil, explicit_email: nil, consent_form: false)
    season_id, female = player.gf_competition_key(license)
    pair = player.gf_active_pair(season_id, female)
    other_team_id = ([pair.erst_team_id, pair.zweit_team_id] - [requesting_team.id]).first
    other_team = Team.find_by(id: other_team_id)
    request = create_unique_request(
      kind: 'swap', player_id: player.id, season_id:, female:, gf_license_pair_id: pair.id,
      license_id: pair.erst_license_id, team_id: pair.erst_team_id,
      existing_license_id: pair.zweit_license_id, existing_team_id: pair.zweit_team_id,
      requesting_club_id: requesting_team.club_id, requested_by: user&.id
    )
    return nil unless request

    planned_consents(requesting_team, other_team, guardian_email, sbk_for_both: true, explicit_email:, consent_form:)
      .each { |attrs| request.consents.create!(attrs) }
    request.refresh_status!
    request
  end

  # --- Zustimmungen ------------------------------------------------------------

  # Zustimmen oder ablehnen. Gibt einen Absagetext oder nil zurück. Eine
  # Ablehnung beendet nur den Antrag, beim Zweitlizenz-Antrag bleibt die Lizenz
  # beantragt (#refuse!).
  #
  # Unter Sperre von Spieler und Antrag (in dieser Reihenfolge, wie bei der
  # Erteilung): Gleichzeitige Zustimmungen sehen einander, und offen/ausstehend
  # wird auf dem gesperrten Stand geprüft. Die Zustimmung wird nicht neu
  # geladen: Beim Upload hängt an ihr die Datei, die Active Storage erst nach
  # dem Commit hochlädt. Mails gehen erst nach dem Commit (Review 23.12.2026).
  #
  # `signer`: Angaben der Sorgeberechtigten auf der Link-Seite (GfConsentSigner,
  # #1087). Leben sie getrennt, entsteht dabei die zweite Zustimmung.
  # `notify: false`, wenn in derselben Transaktion gleich die nächste
  # Zustimmung folgt (GfConsentForm#accept!): Die Mails gehen dann einmal raus.
  def decide_consent!(consent, given, via: 'sm', reason: nil, signer: nil, notify: true)
    request = consent.gf_license_request
    error = nil
    ActiveRecord::Base.transaction(requires_new: true) do
      player.lock!
      request.lock!
      # Über den Link hängt am Objekt keine neue Datei: frisch laden, damit ein
      # gleichzeitiger Upload sichtbar ist.
      consent.lock! if via == 'link'
      error = consent_refusal(request, consent, given, reason, via) || (signer&.refusal if given)
      next if error

      discard_form(consent) if via == 'link'
      signer&.apply! if given
      consent.decide!(given, by: user&.id, via:, reason:)
      if given
        request.refresh_status!
        error = execute_swap!(request) if request.swap? && request.status == 'ready'
      else
        refuse!(request, closing_reason(consent, reason))
      end
      raise ActiveRecord::Rollback if error
    end
    return error if error

    GfLicenseRequestNotifier.after_commit { GfLicenseRequestNotifier.after_consent(request.reload) } if notify
    nil
  end

  # Antrag ablehnen. Beim Zweitlizenz-Antrag bleibt die neue Lizenz beantragt
  # und über ihre Markierung gesperrt: Die Ablehnung löst keine Kosten aus, der
  # Verein korrigiert oder zieht zurück (Festlegung 02.01.2027). Nur mit
  # `end_license` (Saisonwechsel) wird auch die Lizenz abgelehnt. Unter Sperre
  # und nur, solange der Antrag offen ist (sonst false): Erteilt die SBK
  # gleichzeitig, bleibt es bei der Erteilung.
  def refuse!(request, reason, end_license: false)
    player.lock!
    request.lock!
    return false unless request.open?

    request.close!('rejected', by: user&.id, reason:)
    end_second_license!(request, reason) if end_license && request.second_license?
    true
  end

  # Wer den Antrag als Ganzes ablehnen darf, unabhängig vom Stand: der Admin
  # und beim Zweitlizenz-Antrag die SBK, die die neue Lizenz erteilt. Sie gibt
  # keine eigene Zustimmung ab und könnte sonst nur den Lizenzantrag
  # kostenpflichtig ablehnen (Staging-Test 02.01.2027). Beim Tausch lehnt jede
  # SBK über ihre Zustimmung ab.
  def closing_party?(request)
    admin? || (request.second_license? && GfConsentForm.reviewer?(ph, request))
  end

  # Die SBK entscheidet wie sonst erst, wenn alle Zustimmungen vorliegen.
  def may_close?(request)
    closing_party?(request) && (admin? ? request.open? : request.status == 'ready')
  end

  # Antrag durch Admin oder erteilende SBK ablehnen (#refuse!). Absagetext oder
  # nil. Der Stand wird unter Sperre geprüft.
  def close_by_authority!(request, reason)
    return 'Bitte einen Grund angeben.' if reason.blank?

    ActiveRecord::Base.transaction do
      player.lock!
      request.lock!
      next 'Der Antrag ist nicht mehr offen.' unless request.open?
      next 'Es fehlen noch Zustimmungen. Die SBK entscheidet, sobald alle vorliegen.' unless may_close?(request)

      refuse!(request, "#{closing_party_label(request)}: #{reason.to_s.strip}")
      nil
    end
  end

  # Die Lizenz eines schon abgelehnten Antrags beenden (Saisonwechsel): Zu
  # korrigieren ist nichts mehr, und ohne Entscheidung ließe sie sich in der
  # alten Saison erteilen.
  def end_refused!(request, reason)
    player.lock!
    request.lock!
    return false unless request.awaiting_correction?

    request.update!(decision_reason: [request.decision_reason.presence, reason].compact.join(' – '))
    end_second_license!(request, reason)
    true
  end

  # Rückzug durch den Verein wie beim normalen Lizenzantrag: in der Karenzzeit
  # kostenfrei gelöscht, danach `zurückgezogen` (kostenpflichtig). Unter Sperre
  # und nur, solange Antrag und Lizenz offen sind; sonst false. Auch nach einer
  # Ablehnung des Zweitlizenz-Antrags: Er bleibt abgelehnt, die Lizenz endet.
  def withdraw!(request)
    player.lock!
    request.lock!
    refused = request.awaiting_correction?
    return false unless request.open? || refused

    license = request.second_license? && player.license_by_id(request.license_id)
    return false if license && player.gf_base_status(license) != License::REQUESTED

    unless refused
      request.close!('withdrawn', by: user&.id, reason: 'vom Verein zurückgezogen')
      # Auch schon angefragte Vereine erfahren, dass sich ihre Zustimmung erledigt
      # hat. Der Abgleich beim Speichern liest nur offene Anträge und schweigt hier.
      GfLicenseRequestNotifier.after_commit { GfLicenseRequestNotifier.closed(request.reload) }
    end
    return true unless license

    # Reaktivierung nach Transfer: kostenfrei zurück, nicht löschen.
    if License.pending_reactivation?(license)
      license.delete(GfLicenseRequest::LICENSE_KEY)
      player.withdraw_reactivation!(license, user&.id)
      player.save!(validate: false)
      return true
    end

    anchor = License.grace_period_anchor(license['history'])
    if anchor && (Time.current - anchor['created_at'].to_time) < License.grace_period
      player.licenses.reject! { |l| l.is_a?(Hash) && Player.license_entry_id(l).to_s == request.license_id.to_s }
    else
      license.delete(GfLicenseRequest::LICENSE_KEY)
      entry = { 'license_status_id' => License::WITHDRAWN, 'created_by' => user&.id,
                'created_at' => Time.current.iso8601 }
      waive_unsent_express!(request, license, entry)
      (license['history'] ||= []) << entry
    end
    player.save!(validate: false)
    true
  end

  # Kostenfreie Ablehnung der Lizenz (#1063): nur mit offenem oder abgelehntem
  # Zweitlizenz-Antrag und nur für eine Lizenz, die sich kostenfrei ablehnen lässt (laufende Saison, nie
  # erteilt; License.free_rejectable? wie in der Lizenzliste). Die SBK zudem nur,
  # wenn das Kontingent eines beteiligten Teams voll ist; der Admin auch sonst.
  def free_rejection_allowed?(request)
    free_rejection_refusal(request).nil?
  end

  # Absagetext zur kostenfreien Ablehnung oder nil.
  def free_rejection_refusal(request)
    unless request&.second_license? && (request.open? || request.awaiting_correction?)
      return 'Kostenfrei ablehnen lässt sich nur eine Lizenz mit Zweitlizenz-Antrag.'
    end

    license = player.license_by_id(request.license_id)
    unless License.free_rejectable?(license)
      return License.free_rejection_blocked_reason(license, License::DENIED, 'Antrag')
    end
    return nil if admin? || quota_full?(request.team, request.existing_team, request.season_id)

    'Kostenfrei ablehnen darf die SBK nur bei vollem Kontingent.'
  end

  # Hinweis „x weitere Anträge offen“ je Team mit Kontingent: Die Plätze
  # vergibt erst die Erteilung.
  def open_requests_hint(team, existing_team, season_id)
    [team, existing_team].compact.map(&:main_round_team).uniq(&:id).filter_map do |t|
      quota = GfQuota.new(t, season_id:)
      next unless quota.rules&.limit && quota.open_requests.positive?

      { team_name: t.name, open: quota.open_requests, used: quota.used, limit: quota.rules.limit }
    end
  end

  def quota_full?(team, existing_team, season_id)
    teams = [team, existing_team].compact.map(&:main_round_team).uniq(&:id)
    teams.any? { |t| GfQuota.new(t, season_id:).blocked_reasons(player, teams.map(&:id)).any? }
  end

  # Beim Antrag angegebene Adresse der Erziehungsberechtigten: Ist sie die
  # Kontaktadresse eines beteiligten Vereins oder einer seiner Mannschaften,
  # gibt es eine Absage statt eines Antrags ohne Adresse (wie beim Neusenden,
  # Review 23.12.2026). `teams`: die Mannschaften des Antrags.
  def guardian_email_refusal(guardian_email, teams)
    email = guardian_email.to_s.strip.presence
    return nil unless email && minor?

    home = player.home_club(Date.current)
    club_ids = Array(teams).compact.flat_map(&:all_club_ids) + [home&.id]
    return nil unless GfClubAddresses.new(club_ids).contact?(email)

    'Die angegebene Adresse ist eine Kontaktadresse des Vereins, nicht die der Erziehungsberechtigten. Bitte ' \
      'deren Adresse angeben oder das Formular verwenden.'
  end

  # Aktuelle Adresse aus dem Profil (bei Minderjährigen die zuletzt angegebene
  # der Erziehungsberechtigten), für „Erneut senden“.
  def person_email_on_file(club_ids = [])
    person_email(nil, club_ids)
  end

  def minor?
    player.birthdate.present? && player.birthdate > 18.years.ago.to_date
  end

  # --- intern ------------------------------------------------------------------

  def execute_swap!(request)
    player.lock!
    pair = request.gf_license_pair
    unless pair&.active?
      refuse!(request, 'Die Kombination besteht nicht mehr.')
      return nil
    end
    # Hat eine Korrektur (#1061) die Zuordnung seit dem Antrag gedreht, wäre der
    # Tausch ihre Umkehr: Der Antrag endet, der Tausch der Saison bleibt frei.
    if pair.erst_license_id.to_s != request.license_id.to_s
      refuse!(request, 'Die Zuordnung wurde seit dem Antrag geändert; der Tausch entfällt.')
      return nil
    end
    if player.gf_swap_count(pair.season_id, pair.female) >= PlayerGfRoles::GF_ROLE_SWAP_LIMIT
      refuse!(request, 'In dieser Saison wurde bereits getauscht.')
      return nil
    end

    # Über den Antrag entscheiden die SBKs beider Spielbetriebe: am Ereignis
    # kein einzelner zuständiger Spielbetrieb, sondern die der Zustimmungen
    # (Fund 24, Staging-Test 28.12.2026; vorher stand dort „FD“).
    go_ids = request.consents.select { |c| c.party == 'game_operation' }.filter_map(&:game_operation_id).uniq
    pair.swap!(created_by: user&.id, game_operation_id: nil,
               data: { 'gf_license_request_id' => request.id, 'requested_on' => Setting.berlin_date(request.created_at).iso8601,
                       'game_operation_ids' => go_ids })
    player.apply_gf_pair_roles(pair, user&.id, source: 'swap')
    return player.errors.full_messages.to_sentence.presence || 'Speichern fehlgeschlagen.' unless player.save

    request.close!('approved', by: user&.id)
    nil
  end

  private

  # In einem Savepoint: Ein doppelter offener Antrag (Index
  # index_gf_license_requests_one_open) bricht sonst die ganze Transaktion ab.
  def create_unique_request(**attrs)
    GfLicenseRequest.transaction(requires_new: true) { GfLicenseRequest.create!(**attrs) }
  rescue ActiveRecord::RecordNotUnique
    nil
  end

  # Zustimmungen ohne doppelte: Der antragstellende Verein (alle Vereine seiner
  # Mannschaft, auch einer SG) stimmt mit dem Antrag zu.
  def planned_consents(team, other_team, guardian_email, sbk_for_both: false, explicit_email: nil, consent_form: false)
    done = team.all_club_ids.dup
    home = player.home_club(Date.current)
    # Mit Formular keine Adresse und keine Mail, auch wenn eine hinterlegt ist.
    email = person_email(guardian_email, consent_club_ids(team, other_team), explicit: explicit_email) unless consent_form
    list = [{ party: 'person', email: }]
    if home && done.exclude?(home.id)
      list << { party: 'home_club', club_id: home.id }
      done << home.id
    end
    if other_team && !other_team.all_club_ids.intersect?(done)
      list << { party: 'other_club', club_id: other_team.club_id }
    end
    list + sbk_consents(team, other_team, sbk_for_both)
  end

  def sbk_consents(team, other_team, both)
    go_own = team.main_round_league&.game_operation_id
    go_other = other_team&.main_round_league&.game_operation_id
    ids = both ? [go_own, go_other] : [(go_other unless go_other == go_own)]
    ids.compact.uniq.map { |go_id| { party: 'game_operation', game_operation_id: go_id } }
  end

  # Die Kontaktadresse eines beteiligten Vereins gilt nicht als Adresse der
  # Person (GfClubAddresses): Ohne Adresse bleibt das Formular, die SBK
  # bestätigt es (#1087).
  # `explicit`: beim Antrag angegebene Adresse der Person bzw. der
  # Erziehungsberechtigten (Fund 3), vor der hinterlegten.
  def person_email(guardian_email, club_ids = [], explicit: nil)
    email = explicit.to_s.strip.presence ||
            (minor? ? guardian_email.presence || guardian_email_on_file : player.email).to_s.strip.presence
    return nil if email && GfClubAddresses.new(club_ids).contact?(email)

    email
  end

  # Vereine, deren Kontaktadressen nicht als Adresse der Person gelten: beide
  # Mannschaften (mit SG-Partnern) und der Stammverein.
  def consent_club_ids(team, other_team)
    team.all_club_ids + Array(other_team&.all_club_ids) + [player.home_club(Date.current)&.id]
  end

  def guardian_email_on_file
    Array(player.licenses).reverse.filter_map { |l| l.is_a?(Hash) && l['guardian_email'].presence }.first
  end

  def pair_reasons(team, existing_team, season_id, female)
    reasons = []
    own = team.main_round_league
    other = existing_team&.main_round_league
    if own && other && own.division_identity == other.division_identity
      reasons << 'Erst- und Zweitlizenz dürfen nicht in derselben Liga liegen (§ 6.2.a / § 6.3.a LZO).'
    end
    if !female && player.gender.to_s.strip.upcase == 'W'
      reasons << 'Eine Spielerin kann im Herren-Großfeld nur eine Erstlizenz haben, keine Zweitlizenz (§ 6.3.c LZO).'
    end
    reasons << 'In dieser Saison bestand bereits eine Kombination aus Erst- und Zweitlizenz (§ 6.5 LZO).' if
      combination_used?(season_id, female)
    reasons
  end

  # § 6.5: einmal je Saison; erneut nur nach nationalem Transfer (dieselbe
  # Kombination prüft die Erteilung).
  def combination_used?(season_id, female)
    pairs = GfLicensePair.counted_for(player.id, season_id, female)
    return false unless pairs.exists?

    last = pairs.order(:created_at).last
    !(last.dissolved_reason == 'transfer' &&
      TransferRequest.where(player_id: player.id, request_type: 'transfer', status: 'approved')
                     .where(updated_at: last.created_at..).exists?)
  end

  def end_second_license!(request, reason)
    player.lock!
    license = player.license_by_id(request.license_id)
    return unless license

    license.delete(GfLicenseRequest::LICENSE_KEY)
    if player.gf_base_status(license) == License::REQUESTED
      entry = { 'license_status_id' => License::DENIED, 'created_by' => user&.id, 'created_at' => Time.current.iso8601,
                'reason' => "Zweitlizenz-Antrag: #{reason}" }
      waive_unsent_express!(request, license, entry)
      (license['history'] ||= []) << entry
    end
    player.save!(validate: false)
  end

  # Express beim Zweitlizenz-Antrag (Festlegung 23.12.2026): Endet der Antrag,
  # bevor die SBK benachrichtigt wurde (GfLicenseRequestNotifier.express_ready),
  # entfällt der Zuschlag; die Lizenzgebühr bleibt. Vermerk am Schlusseintrag.
  def waive_unsent_express!(request, license, entry)
    return unless license['express'].present? && !request.express_announced?

    license['express'] = false
    entry[License::EXPRESS_WAIVED_KEY] = true
  end

  def closing_party_label(request)
    return 'FD-Administration' if admin?

    go = GfConsentForm.authority(request)
    "SBK #{go.short_name.presence || go.name}"
  end

  # Der Grund steht dauerhaft im Lizenzverlauf und in den Mails an die Vereine.
  # Grund und Sorgerechtslage der Person bzw. ihrer Sorgeberechtigten gehören
  # dort nicht hin; sie bleiben an der Zustimmung (Löschfrist, #1087).
  def closing_reason(consent, reason)
    return 'Keine Zustimmung der Person bzw. der Sorgeberechtigten' if consent.person?

    "Keine Zustimmung: #{consent.label}#{" (#{reason})" if reason.present?}"
  end

  # Entscheidet die Person doch über den Link, ist ein hochgeladenes Formular
  # erledigt (nur beim Admin möglich, #1087).
  def discard_form(consent)
    return unless consent.document.attached? || consent.document_status

    consent.assign_attributes(document_status: nil, document_reject_reason: nil, signer_name: nil,
                              second_signer_name: nil, custody: nil)
    GfLicenseRequestNotifier.after_commit { consent.document.purge }
  end

  def consent_refusal(request, consent, given, reason, via)
    return 'Der Antrag ist nicht mehr offen.' unless request.open?
    # Frisch aus der Datenbank, ohne das Objekt neu zu laden (siehe oben).
    unless GfLicenseConsent.where(id: consent.id).pick(:status) == 'pending'
      return 'Diese Zustimmung ist bereits erteilt bzw. abgelehnt.'
    end
    # Während der Anfrage neu gesendet oder auf das Formular umgestellt.
    return 'Dieser Link gilt nicht mehr.' if via == 'link' && consent.token_digest.blank?

    if via == 'link' && consent.outgrown_guardian_link?
      return 'Die Person ist inzwischen volljährig und entscheidet selbst. Bitte den Verein, die Anfrage an ihre ' \
             'eigene Adresse zu senden.'
    end
    if via == 'upload' && GfLicenseConsent.where(id: consent.id).pick(:document_status) != 'pending'
      return GfConsentForm::CHANGED
    end
    if consent.party == 'game_operation' && !request.club_consents_complete?
      return 'Die SBK entscheidet, sobald Person und Vereine zugestimmt haben.'
    end
    # Vereine und SBK begründen eine Ablehnung, für die Person ist der Grund
    # freiwillig.
    return 'Bitte einen Grund für die Ablehnung angeben.' if !given && !consent.person? && reason.blank?

    nil
  end
end
