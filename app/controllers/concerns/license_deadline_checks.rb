# Ende der Lizenzierung (#1062 Teil B, SPO § 2): Lizenzanträge für Mannschaften
# in Ligen des FD-Spielbetriebs nur bis `license_end_fd` (Vorgabe 28.02.), für
# Ligen eines Landesverbands bis zu dessen Wert `license_deadline` (leer = keine
# Frist, vererbt im Verbund). Maßgeblich ist der Antragszeitpunkt: Ein vorher
# gestellter Antrag kann danach noch erteilt werden. Der Admin darf übergehen.
#
# Auch „erneut beantragen“ und die Reaktivierung sind neue Anträge (siehe
# License.application_time) und fallen darunter.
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
  def license_request_closed?(team, ph, express: false)
    target = team && license_request_target(team).first
    closed = license_period_closed_message(target, ph) || (express && express_cutoff_message(target, ph))
    return false unless closed

    render json: { message: closed }, status: :unprocessable_entity
    true
  end

  def license_period_closed_message(team, ph)
    return nil if ph[:admin].present?

    deadline, label = license_period_end(team&.league)
    return nil unless deadline && Setting.berlin_today > deadline

    "Die Lizenzierung für diese Liga endete am #{label}. " \
      'Ein Lizenzantrag ist nur noch durch die FD-Administration möglich.'
  end

  # Express-Antrag (LZO § 4.8, GBO): nach `express_request_cutoff` (Vorgabe
  # Freitag 12:00 Uhr) vor dem nächsten Spieltag der Mannschaft nicht mehr für
  # diesen Spieltag. Gilt wie der Antragsschluss im FD-Spielbetrieb immer, in
  # Ligen eines Landesverbands nur, wenn er es eingestellt hat.
  def express_cutoff_message(team, ph)
    return nil if ph[:admin].present?

    info = request_cutoff_info(team)
    return nil unless info && Time.current > info[:express_cutoff]

    "Ein Expressantrag für den Spieltag am #{info[:game_date].strftime('%d.%m.%Y')} war nur bis " \
      "#{info[:express_cutoff].strftime('%d.%m.%Y %H:%M')} Uhr möglich " \
      "(#{Setting.deadline_label('express_request_cutoff')})."
  end

  # Antragsschluss für den nächsten Spieltag der Mannschaft, für den Hinweis im
  # Antragsformular („gilt frühestens für den Spieltag am …“). nil, wenn keiner
  # gilt oder kein Spieltag angesetzt ist.
  def request_cutoff_info(team)
    league = team&.league
    return nil unless league && request_cutoff_applies?(league)

    game_date = next_game_date(team)
    return nil unless game_date

    { game_date:, cutoff: Setting.cutoff_before('license_request_cutoff', game_date),
      express_cutoff: Setting.cutoff_before('express_request_cutoff', game_date) }
  end

  def request_cutoff_applies?(league)
    go = league.game_operation
    go&.national.present? || go&.state_association&.effective_license_request_cutoff_enabled.present?
  end

  def next_game_date(team)
    raw = Game.joins(:game_day)
              .where('games.home_team_id = :t OR games.guest_team_id = :t', t: team.id)
              .where('game_days.date >= ?', Setting.berlin_today.iso8601)
              .minimum('game_days.date')
    raw && Date.parse(raw.to_s)
  rescue Date::Error
    nil
  end

  # Für das Antragsformular (ClubsController#team_licenses_hash): Ende der
  # Lizenzierung und Antragsschluss vor dem nächsten Spieltag. Nur Hinweise; die
  # Absage kommt aus request_license.
  def license_deadline_hints(team)
    period_end, label = license_period_end(team&.league)
    info = request_cutoff_info(team)
    now = Time.current
    {
      license_period_end: period_end && { date: period_end.iso8601, label:,
                                          closed: Setting.berlin_today > period_end },
      license_request_cutoff: info && {
        game_date: info[:game_date].iso8601, cutoff: info[:cutoff].iso8601,
        express_cutoff: info[:express_cutoff].iso8601,
        after_cutoff: now > info[:cutoff], after_express_cutoff: now > info[:express_cutoff]
      }
    }
  end

  # [Datum, Text] des Endes der Lizenzierung oder nil.
  def license_period_end(league)
    return nil unless league&.season_id.present?

    go = league.game_operation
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
end
