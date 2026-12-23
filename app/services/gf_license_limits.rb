# Prüfungen nach § 6.2 / § 6.3 / § 4.2 LZO beim Antrag und bei der Erteilung
# (api#891 Abschnitt 6). Admin darf übergehen; der Aufrufer fragt nur für
# Nicht-Admins.
#
#   - Höchstens zwei erteilte GF-Erwachsenenlizenzen (Herren und Damen
#     zusammen), gezählt im Ligenwettbewerb und an reinen Pokal-Mannschaften;
#     ohne Kopien aus Vorrunden, ohne DM und Trophy, ohne Lizenzen mit Ausnahme.
#   - Höchstens eine reine Pokal-Mannschaft je Pokal.
#   - Erst- und Zweitlizenz nicht in derselben Liga (Liga-Kennung der Hauptrunde).
#   - Eine Spielerin hat im Herren-Großfeld keine Zweitlizenz (§ 6.3.c).
class GfLicenseLimits
  MAX_GF_LICENSES = 2

  def initialize(player)
    @player = player
  end

  attr_reader :player

  # Vor einem neuen Antrag für `team`.
  def request_blocked_reason(team)
    league = team&.league
    return nil unless league&.gf_counting_competition?

    held = counting_licenses(statuses: [License::APPROVED]).reject { |l| l['team_id'].to_i == team.id }
    return too_many_message(held) if held.size >= MAX_GF_LICENSES

    cup_team_conflict(team, [License::APPROVED, License::REQUESTED])
  end

  # Bei der Erteilung von `license` (Status im Speicher noch nicht erteilt oder
  # gerade erteilt).
  def approval_blocked_reason(license)
    return nil if player.gf_copy?(license) || player.gf_exception?(license)

    team = player.gf_team_of(license)
    league = team&.league
    return nil unless league&.gf_counting_competition?

    held = counting_licenses(statuses: [License::APPROVED]).reject { |l| same?(l, license) }
    return too_many_message(held) if held.size >= MAX_GF_LICENSES

    cup_team_conflict(team, [License::APPROVED], except: license)
  end

  # Wenn aus zwei Lizenzen ein Paar wird.
  def pair_blocked_reason(license_a, license_b, female_competition)
    league_a = player.gf_team_of(license_a)&.main_round_league
    league_b = player.gf_team_of(license_b)&.main_round_league
    if league_a && league_b && league_a.division_identity == league_b.division_identity
      return 'Erst- und Zweitlizenz dürfen nicht in derselben Liga liegen (§ 6.2.a / § 6.3.a LZO).'
    end

    if !female_competition && female_player?
      return 'Eine Spielerin kann im Herren-Großfeld nur eine Erstlizenz haben, keine Zweitlizenz (§ 6.3.c LZO).'
    end

    nil
  end

  # Zählende Lizenzen: Basis-Status, ohne Kopien und Ausnahmen, laufende und
  # kommende Saison.
  def counting_licenses(statuses:)
    current = Setting.current_season_id.to_i
    Array(player.licenses).select do |l|
      next false unless l.is_a?(Hash)
      next false if l['season_id'].blank? || l['season_id'].to_i < current
      next false if player.gf_copy?(l) || player.gf_exception?(l)
      next false unless statuses.include?(player.gf_base_status(l))

      player.gf_league_of(l)&.gf_counting_competition?
    end
  end

  private

  def same?(one, two)
    Player.license_entry_id(one) == Player.license_entry_id(two)
  end

  def female_player?
    player.gender.to_s.strip.upcase == 'W'
  end

  def too_many_message(held)
    names = held.first(2).map do |l|
      t = player.gf_team_of(l)
      [t&.name, t&.league&.name].compact.join(' – ')
    end
    "Die Person hat bereits zwei erteilte Großfeld-Lizenzen im Erwachsenenbereich (#{names.join('; ')}). " \
      'Eine weitere ist nicht zulässig (§ 6.2 / § 6.3 LZO).'
  end

  # Reine Pokal-Mannschaft: Hauptliga im Modus Pokal. Je Pokal höchstens eine.
  def cup_team_conflict(team, statuses, except: nil)
    return nil unless team.league&.gf_cup_competition?

    other = Array(player.licenses).find do |l|
      next false if except && same?(l, except)
      next false if l['team_id'].to_i == team.id
      next false unless statuses.include?(player.gf_base_status(l))

      player.gf_team_of(l)&.league_id == team.league_id
    end
    return nil unless other

    "Die Person hat in diesem Pokal bereits eine Lizenz für die Pokal-Mannschaft #{player.gf_team_of(other)&.name}. " \
      'Je Pokal ist nur eine reine Pokal-Mannschaft zulässig (§ 4.2 LZO).'
  end
end
