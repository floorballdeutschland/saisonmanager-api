# frozen_string_literal: true

# Über welchen YouTube-Streamschlüssel ein Spiel gesendet wird (#877).
#
# DIE EINZIGE STELLE, DIE DAS BEANTWORTET. Der Streaming-Bereich (Anlegen) und der
# StreamWatchdog (Überwachen) fragen beide hier, damit sie nicht auseinanderlaufen --
# der Unterschied fiele sonst erst auf, wenn der Wächter die falsche Übertragung
# beendet. Gesendet wird aus der Halle, der Schlüssel gehört deshalb dem AUSRICHTER.
#
# Reihenfolge:
#
#   1. Spiel ohne Mannschaft aus einer anderen Liga (jedes Ligaspiel, auch ein
#      Spiel zweier reiner Pokalteams): Es gilt allein GameDay#hosting_team, wie
#      vor #877, also deren Schlüssel oder keiner. Bei mehreren oder keiner
#      Mannschaft des Ausrichters in der Liga bleibt es bei "kein Schlüssel" --
#      ein solches Spiel läuft nie über einen geratenen oder fremden Schlüssel.
#   2. Ligaübergreifendes Spiel (Pokal mit Ligamannschaften u. a.): Das spielende Team des
#      Ausrichters hat einen eigenen Schlüssel → dieser. Es ist dieselbe Mannschaft
#      wie in der Liga, einen eigenen Pokalschlüssel gibt es nicht.
#   3. Sonst die Schlüssel der übrigen Mannschaften des Vereins derselben Saison,
#      bei einer Spielgemeinschaft aller beteiligten Vereine. Genau einer wird
#      genommen, bei mehreren entscheidet eine Auswahl von Hand
#      (`games.stream_key_team_id`).
#   4. Hat der Ausrichter keinen Schlüssel, gibt es keine Übertragung, auch wenn
#      der Gast einen hätte.
class GameStreamKey
  REASONS = {
    'no_host' => 'Kein Ausrichter am Spieltag – keine Übertragung möglich',
    'host_without_key' => 'Ausrichter ohne Streamschlüssel – keine Übertragung nötig',
    'ambiguous_host' => 'Ausrichter hat mehrere Mannschaften in dieser Liga – Schlüssel nicht eindeutig',
    'choice_required' => 'Mehrere Schlüssel im Verein – bitte einen auswählen'
  }.freeze

  Result = Struct.new(:team, :options, :source, :reason, keyword_init: true) do
    def key
      team&.stream_key
    end

    def choice_required?
      reason == 'choice_required'
    end

    def reason_text
      REASONS[reason]
    end
  end

  def self.for(game)
    new(game).result
  end

  # Die Spiele an diesen Tagen, die über einen der Schlüssel dieser Mannschaften
  # laufen. Für den Wächter: Er kennt nur den Schlüssel einer laufenden Übertragung.
  def self.games_using(teams, dates)
    return [] if teams.blank?

    team_ids = teams.map(&:id)
    club_ids = teams.flat_map(&:all_club_ids).compact.uniq
    spieltage = GameDay.where(date: dates.map(&:to_s))
                       .where('league_id IN (:leagues) OR club_id IN (:clubs)',
                              leagues: teams.map(&:league_id).uniq, clubs: club_ids.presence || [0])
    Game.where(game_day_id: spieltage.select(:id))
        .preload(:home_team, :guest_team, game_day: :league)
        .to_a
        .select { |spiel| team_ids.include?(self.for(spiel).team&.id) }
  end

  def initialize(game)
    @game = game
    @game_day = game.game_day
  end

  def result
    host_club_id = @game_day&.club_id
    return none('no_host') if host_club_id.blank?

    return liga_ergebnis(host_club_id) unless ligauebergreifend?

    playing = host_teams_in_game(host_club_id)
    eigene = playing.select { |team| team.stream_key.present? }
    return found(eigene.first, eigene, 'team') if eigene.size == 1

    options = eigene.presence || club_key_teams(host_club_id, playing)
    return none('host_without_key') if options.empty?

    gewaehlt = options.find { |team| team.id == @game.stream_key_team_id }
    return found(gewaehlt, options, 'auswahl') if gewaehlt
    return found(options.first, options, 'verein') if options.size == 1

    Result.new(team: nil, options:, source: nil, reason: 'choice_required')
  end

  private

  # Spielt in DIESEM Spiel eine Mannschaft aus einer anderen Liga als der des
  # Spieltags? Das ist der Pokal (die Ligamannschaften spielen dort mit ihrem
  # Datensatz aus der Liga) und jeder andere ligaübergreifende Wettbewerb. Nur dann
  # gelten die Schritte 2 bis 4. Je Spiel und nicht je Spieltag (Review zu #877):
  # Eine Pokalliga hat auch eigene Pokalteams, und ein Ligaspieltag mit neutralem
  # Ausrichter (Hallengeber, Finalturnier) bleibt so, wie er vor #877 war.
  def ligauebergreifend?
    [@game.home_team, @game.guest_team].compact.any? { |team| team.league_id != @game_day.league_id }
  end

  def liga_ergebnis(host_club_id)
    liga_team = @game_day.hosting_team
    if liga_team.nil?
      eigene = Team.by_club_id(host_club_id).where(league_id: @game_day.league_id).exists?
      return none(eigene ? 'ambiguous_host' : 'host_without_key')
    end
    return none('host_without_key') if liga_team.stream_key.blank?

    found(liga_team, [liga_team], 'liga')
  end

  def found(team, options, source)
    Result.new(team:, options:, source:, reason: nil)
  end

  def none(reason)
    Result.new(team: nil, options: [], source: nil, reason:)
  end

  # Die Mannschaften des Ausrichters in diesem Spiel. Meist eine, bei einem
  # vereinsinternen Duell zwei.
  def host_teams_in_game(host_club_id)
    [@game.home_team, @game.guest_team].compact.select do |team|
      team.all_club_ids.compact.map(&:to_i).include?(host_club_id.to_i)
    end
  end

  # Mannschaften mit Schlüssel aus dem Verein des Ausrichters und, bei einer
  # Spielgemeinschaft, aus allen ihren Vereinen. Nur die Saison des Spiels: Die
  # Mannschaften werden je Saison neu angelegt, und ein Schlüssel der Vorsaison
  # gehört nicht mehr zum laufenden Kanal.
  def club_key_teams(host_club_id, playing)
    club_ids = ([host_club_id] + playing.flat_map(&:all_club_ids)).compact.map(&:to_i).uniq
    season_id = @game_day.league&.season_id
    return [] if season_id.blank?

    Team.where.not(stream_key: [nil, ''])
        .joins(:league).where(leagues: { season_id: season_id.to_s })
        .where('teams.club_id IN (:ids) OR (teams.syndicate AND teams.syndicate_clubs && ARRAY[:ids]::integer[])',
               ids: club_ids)
        .includes(:league)
        .order('leagues.name', :id)
        .to_a
  end
end
