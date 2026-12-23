# Ende der Lizenzierung (#1062 Teil B, SPO § 2): Lizenzanträge für Mannschaften
# in Ligen des FD-Spielbetriebs nur bis `license_end_fd` (Vorgabe 28.02.), für
# Ligen eines Landesverbands bis zu dessen Wert `license_deadline` (leer = keine
# Frist, vererbt im Verbund). Maßgeblich ist der Antragszeitpunkt: Ein vorher
# gestellter Antrag kann danach noch erteilt werden. Der Admin darf übergehen.
#
# Es zählt die erste Beantragung (License.application_time, Festlegung
# 23.12.2026): „Erneut beantragen“ einer vor der Frist beantragten Lizenz geht
# auch danach noch; die Reaktivierung nach Transfer ist ein neuer Antrag.
#
# Fortführungen im FD-Spielbetrieb (Relegation, Playoff, Meisterschaft …)
# haben kein Ende der Lizenzierung: Ein neues Team ohne Vorrunde bekommt nach
# dem 28.02. die Spielberechtigung durch die SBK FD (GfPlayability
# fd_round_late, Festlegung 23.12.2026).
module LicenseDeadlineChecks
  extend ActiveSupport::Concern

  private

  # § 6 / Fortführung (LicenseRequestContinuation) oder Frist: gibt true zurück,
  # wenn die Absage gerendert ist.
  def license_request_refused?(ph, team, express)
    license_request_answered?(ph, team) || license_request_closed?(team, ph, express:)
  end

  # Rendert die Absage und gibt true zurück, wenn die Lizenzierung der Liga
  # (bei einer Fortführung: der Hauptrunde, an der der Antrag entsteht) beendet
  # ist oder ein Expressantrag zu spät kommt.
  #
  # `license`: die wieder eingestellte Lizenz (mit `_licenses` für Kopien). Ihr
  # erster Antrag entscheidet über das Ende der Lizenzierung.
  #
  # Das Ende der Lizenzierung misst die Liga, an der der Antrag entsteht (bei
  # einer Fortführung die Hauptrunde), den Express-Schluss das nächste Spiel
  # der Mannschaft, für die der Verein beantragt (bei einer Fortführung die
  # Fortführung). Das Antragsformular rechnet genauso (license_deadline_hints,
  # Review 23.12.2026).
  def license_request_closed?(team, ph, express: false, license: nil)
    target = team&.stored_main_round_team
    closed = license_period_closed_message(target, ph, license) ||
             (express && express_cutoff_message(team, ph))
    return false unless closed

    render json: { message: closed }, status: :unprocessable_entity
    true
  end

  def license_period_closed_message(team, ph, license = nil)
    return nil if ph[:admin].present?

    deadline, label = license_period_end(team&.league)
    return nil unless deadline && Setting.berlin_today > deadline
    return nil if license && first_application_before?(license, deadline)

    "Die Lizenzierung für diese Liga endete am #{label}. " \
      'Ein Lizenzantrag ist nur noch durch die FD-Administration möglich.'
  end

  # Express-Antrag (LZO § 4.8, GBO): nach dem Express-Schluss vor dem nächsten
  # Spiel der Mannschaft nicht mehr für dieses Spiel (LicenseRequestCutoffs). Im
  # FD-Spielbetrieb Vorgabe Freitag 12:00 Uhr, im Landesverband dessen Wert;
  # ohne Wert bis Spielbeginn, dann greift die Absage nie. Als normaler Antrag
  # geht er weiter und gilt ab dem folgenden Spieltag.
  def express_cutoff_message(team, ph)
    return nil if ph[:admin].present?

    info = request_cutoff_info(team)
    return nil unless info && Time.current > info[:express_cutoff]

    "Ein Expressantrag für den Spieltag am #{info[:game_date].strftime('%d.%m.%Y')} war nur bis " \
      "#{info[:express_cutoff].strftime('%d.%m.%Y %H:%M')} Uhr möglich (#{info[:express_text]}). " \
      'Bitte als normalen Antrag stellen; er gilt dann ab dem folgenden Spieltag.'
  end

  # Antragsschluss und Express-Schluss für das nächste Spiel der Mannschaft,
  # das noch nicht begonnen hat. Der Express-Schluss kommt aus der Liga, wegen
  # der der Expressantrag möglich ist (Team#express_license_league), sonst aus
  # der Liga der Mannschaft. nil ohne angesetztes Spiel.
  def request_cutoff_info(team)
    game = team && LicenseRequestCutoffs.next_game(team)
    return nil unless game

    rules = LicenseRequestCutoffs.rules(team.league)
    express_rules = LicenseRequestCutoffs.rules(team.express_license_league || team.league)
    { game_date: game[:date], game_start: game[:start],
      cutoff: LicenseRequestCutoffs.request_cutoff(rules, game[:date]),
      express_cutoff: LicenseRequestCutoffs.express_cutoff(express_rules, game[:date], game[:start]),
      express_text: LicenseRequestCutoffs.express_text(express_rules) }
  end

  # Für das Antragsformular (ClubsController#team_licenses_hash): Ende der
  # Lizenzierung und Fristen vor dem nächsten Spiel. Nur Hinweise; die Absage
  # kommt aus request_license.
  def license_deadline_hints(team)
    period_end, label = license_period_end(team&.stored_main_round_team&.league)
    {
      license_period_end: period_end && { date: period_end.iso8601, label:,
                                          closed: Setting.berlin_today > period_end },
      license_request_cutoff: request_cutoff_hint(team)
    }
  end

  def request_cutoff_hint(team)
    info = request_cutoff_info(team)
    return nil unless info && (info[:cutoff] || team.express_license_league)

    now = Time.current
    {
      game_date: info[:game_date].iso8601, game_start: info[:game_start]&.iso8601,
      cutoff: info[:cutoff]&.iso8601, express_cutoff: info[:express_cutoff]&.iso8601,
      express_text: info[:express_text],
      after_cutoff: info[:cutoff].present? && now > info[:cutoff],
      after_express_cutoff: info[:express_cutoff].present? && now > info[:express_cutoff],
      # Haken gesperrt? Der Admin ist von der Absage ausgenommen (Review 23.12.).
      express_locked: info[:express_cutoff].present? && now > info[:express_cutoff] &&
        current_user&.permission_hash&.dig(:admin).blank?
    }
  end

  def first_application_before?(license, deadline)
    applied = License.application_time(license.except('_licenses'), licenses: license['_licenses'])
    applied.present? && Setting.berlin_date(applied) <= deadline
  end

  # [Datum, Text] des Endes der Lizenzierung oder nil. Fortführungen im
  # FD-Spielbetrieb haben keins (siehe oben).
  def license_period_end(league)
    return nil unless league&.season_id.present?

    go = league.game_operation
    return nil if go&.national && league.continuation_type.present?

    if go&.national
      [Setting.deadline_in_season('license_end_fd', league.season_id), Setting.deadline_label('license_end_fd')]
    else
      lv_license_period_end(go&.state_association, league.season_id)
    end
  end

  def lv_license_period_end(state_association, season_id)
    month_day = state_association&.effective_license_deadline
    start_year = Setting.season_start_year(season_id)
    return nil unless month_day && start_year

    month, day = month_day.split('-').map(&:to_i)
    day = 28 if month == 2 && day == 29
    date = Date.new(month >= 8 ? start_year : start_year + 1, month, day)
    label = "#{day.to_s.rjust(2, '0')}.#{month.to_s.rjust(2, '0')}."
    [date, "#{label} (#{state_association.short_name.presence || state_association.name})"]
  rescue Date::Error
    nil
  end

  # Setting.season_start_year statt eines eigenen Parsers: Vorher stand hier
  # `seasons[...]['name'].split('/').first.to_i`, und das war doppelt anfällig.
  # Bei einem blanken String unter der Saison liefert String#[]('name') still nil.
  # Und `split('/').first` verlangt, dass der Name mit den Ziffern BEGINNT — bei
  # „Saison 2026/27" ergibt `'Saison 2026'.to_i` eine 0. Genau diese Schreibweise
  # kommt im Bestand vor (Setting.season_start_year nennt beide). In beiden Fällen
  # fiel die Gültigkeit still auf das Kalenderjahr, die Lizenz war also ein Jahr zu
  # kurz gültig und konnte im Genehmigungsmoment schon abgelaufen sein.
  #
  # Ohne lesbares Jahr bleibt es beim Kalenderjahr, aber nicht mehr stumm: Hier
  # entstehen geschriebene Daten (`licenses[..]['valid_until']`), und ohne Signal
  # erfährt niemand davon. Bewusst kein 422: Eine Fehlkonfiguration im Saisonnamen
  # darf die Lizenzerteilung nicht blockieren, das wäre ein Betriebsausfall als
  # Antwort auf einen Tippfehler.
  def default_license_valid_until(season_id)
    date = Setting.deadline_in_season('license_valid_until', season_id)
    return date if date

    if defined?(Sentry)
      Sentry.capture_message("Lizenz-Gueltigkeit ohne Saisonjahr (season_id=#{season_id}), " \
                             'faellt auf das Kalenderjahr zurueck')
    end
    Setting.deadline_date('license_valid_until', Date.current.year)
  end

  # Wiedereinstellen nur in der laufenden oder einer kommenden Saison, Admin
  # ausgenommen: Einen Antrag in einer vergangenen Saison schlösse kein
  # Saisonwechsel mehr (Review 23.12.2026). Rendert die Absage.
  def past_season_reenable_refused?(license, ph)
    return false if ph[:admin].present?

    season = Setting.season_start_year(license['season_id'])
    current = Setting.season_start_year(Setting.current_season_id)
    past = season && current ? season < current : license['season_id'].to_i < Setting.current_season_id.to_i
    return false unless past

    render json: { message: 'Lizenzen vergangener Saisons stellt nur der Admin wieder ein.' },
           status: :unprocessable_entity
    true
  end
end
