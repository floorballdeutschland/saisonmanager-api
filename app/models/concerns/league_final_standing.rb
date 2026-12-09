# Endplatzierung eines Turniers (Modus „Meisterschaft"), berechnet aus den
# Platzierungsspielen und der Gruppentabelle (#998).
#
# Ein Platzierungsspiel ist ein Spiel ohne Gruppe. Trägt es `decides_place`,
# erhält sein Sieger diesen Platz und der Verlierer den nächsten (Finale = 1,
# Spiel um Platz 3 = 3). Spiele ohne den Wert -- etwa Halbfinale oder
# Überkreuzspiele mit Folgespiel -- vergeben keinen Platz.
#
# Regeln (abgestimmt im Issue):
#
# 1. Entschieden ist ein Spiel nur, wenn es beendet ist und eine Seite mehr Tore
#    hat. Ein einseitiges Forfait zählt, ein beidseitiges nicht. Steht ein
#    Protest, gilt der Platz „unter Vorbehalt".
# 2. Ist es nicht entschieden, die Teams stehen aber fest, teilen sie den
#    Bereich vorläufig („5.–6."). Stehen sie nicht fest, bleibt er offen.
# 3. Vergeben mehrere Spiele denselben Platz (Überkreuzspiele ohne Folgespiel),
#    teilen sich die Sieger die oberen und die Verlierer die unteren Plätze.
# 4. Teams ohne Platzierungsspiel nehmen die übrigen Plätze ein, sortiert nach
#    Gruppenplatz. Bei gleichem Gruppenplatz entscheidet
#    `final_standing_tiebreak`: `shared` = geteilter Platz, `compare` = Punkte,
#    Tordifferenz und Tore je Spiel, danach geteilter Platz.
# 5. Widersprüche (ein Team bekäme zwei Plätze, Bereiche überlappen, die
#    Platzzahl geht nicht auf) lassen die betroffenen Plätze offen und erzeugen
#    einen Hinweis. Lieber ein offener Platz als ein falscher.
#
# Hinweise (`issues`) enthalten keine Personendaten, nur Plätze, Spielnummern
# und Teamnamen; das Frontend zeigt sie nur angemeldeten Admins und SBK.
module LeagueFinalStanding
  extend ActiveSupport::Concern

  FINAL_STANDING_TIEBREAKS = %w[shared compare].freeze

  included do
    validates :final_standing_tiebreak, inclusion: { in: FINAL_STANDING_TIEBREAKS }
    # Die Spiele leeren den Cache selbst (Game#flush_league_caches); eine
    # geänderte Wertungsregel an der Liga soll nicht bis zu fünf Minuten auf
    # sich warten lassen.
    after_save :flush_final_standing_cache, if: :saved_change_to_final_standing_tiebreak?
  end

  def final_standing
    FinalStanding.new(self).call
  end

  def flush_final_standing_cache
    Rails.cache.delete("leagues/#{id}/final_standing")
  end

  # Rechnet die Endplatzierung einer Liga. Eigene Klasse, damit der Zwischenstand
  # (Einträge, Hinweise) nicht als Instanzvariablen an der Liga hängt.
  class FinalStanding
    def initialize(league)
      @league = league
      @issues = []
    end

    def call
      all_games = @league.games
      placement_games = all_games.select { |g| g.group_identifier.blank? && g.decides_place.present? }
      return empty_result if placement_games.empty?

      @group_games = all_games.select { |g| g.group_identifier.present? }
      @teams = collect_teams(all_games)

      entries = placement_entries(placement_games)
      entries = drop_conflicts(entries)
      entries += remaining_entries(entries, placement_games)

      places = with_open_places(entries)
      {
        available: true,
        complete: complete?(places),
        teams_count: @teams.size,
        places: places,
        issues: @issues
      }
    end

    private

    def empty_result
      { available: false, complete: false, teams_count: 0, places: [], issues: [] }
    end

    # Alle Teams des Turniers: aus Gruppen- und Platzierungsspielen, mit dem,
    # was die Ausgabe je Team braucht.
    def collect_teams(games)
      teams = {}
      games.each do |game|
        [game.home_team, game.guest_team].compact.each do |team|
          teams[team.id] ||= {
            team_id: team.id,
            team_name: team.name,
            team_logo: team.logo_url_fallback,
            team_logo_small: team.logo_small_url_fallback
          }
        end
      end
      teams
    end

    # --- Regeln 1–3: Platzierungsspiele -----------------------------------

    def placement_entries(placement_games)
      placement_games.group_by(&:decides_place).sort.flat_map do |place, games|
        count = games.size
        next [] if beyond_teams?(place, count, games)

        if count > 1
          numbers = games.map(&:game_number).sort_by(&:to_i).join(', ')
          @issues << issue('info', "Platz #{place} wird von #{count} Spielen gemeinsam vergeben " \
                                   "(Spiele #{numbers}): Sieger teilen Platz #{range_label(place, place + count - 1)}, " \
                                   "Verlierer Platz #{range_label(place + count, place + (2 * count) - 1)}.")
        end

        games.flat_map { |game| entries_for_game(game, place, count) }
      end
    end

    # Ein Platz jenseits der Teamzahl ist ein Tippfehler (33 statt 3) oder ein
    # vergessenes Team. Die Spiele vergeben dann nichts, ihre Teams bleiben für
    # sie reserviert und deren Plätze offen, statt hinten anzuhängen (Fachtest
    # Staging).
    def beyond_teams?(place, count, games)
      last = place + (2 * count) - 1
      return false if last <= @teams.size

      numbers = games.map(&:game_number).sort_by(&:to_i).join(', ')
      label = count > 1 ? "Spiele #{numbers} vergeben" : "Spiel #{numbers} vergibt"
      @issues << issue('error', "#{label} Platz #{range_label(place, last)}, das Turnier hat aber nur " \
                                "#{@teams.size} Teams. Bitte „Entscheidet Platz“ prüfen; die Plätze bleiben offen.")
      true
    end

    def entries_for_game(game, place, count)
      winners = [place, place + count - 1]
      losers = [place + count, place + (2 * count) - 1]

      if decided?(game)
        winner_id, loser_id = winner_and_loser(game)
        [
          game_entry(winner_id, *winners, game, provisional: false),
          game_entry(loser_id, *losers, game, provisional: false)
        ]
      elsif game.home_team_id.present? && game.guest_team_id.present?
        [game.home_team_id, game.guest_team_id].map do |team_id|
          game_entry(team_id, winners.first, losers.last, game, provisional: true)
        end
      else
        []
      end
    end

    def decided?(game)
      return false unless game.ended && game.home_team_id.present? && game.guest_team_id.present?
      return false if game.forfait.to_i == 3

      result = game.result
      return false if result.nil?

      if result[:home_goals] == result[:guest_goals]
        @issues << issue('error', "Spiel #{game.game_number} entscheidet Platz #{game.decides_place}, " \
                                  'ist aber unentschieden beendet. Die Plätze bleiben offen.')
        return false
      end

      true
    end

    def winner_and_loser(game)
      result = game.result
      if result[:home_goals] > result[:guest_goals]
        [game.home_team_id, game.guest_team_id]
      else
        [game.guest_team_id, game.home_team_id]
      end
    end

    def game_entry(team_id, place_from, place_to, game, provisional:)
      {
        team_id: team_id,
        place_from: place_from,
        place_to: place_to,
        provisional: provisional,
        under_reserve: game.protest == true,
        source: {
          kind: 'game',
          game_id: game.id,
          game_number: game.game_number,
          title: game.series_title.presence || "Spiel #{game.game_number}",
          result_string: game.started ? game.result_string : nil
        }
      }
    end

    # --- Regel 5: Widersprüche --------------------------------------------

    def drop_conflicts(entries)
      bad = Set.new

      entries.group_by { |e| e[:team_id] }.each do |team_id, team_entries|
        next if team_entries.size == 1

        bad.merge(team_entries.map(&:object_id))
        @issues << issue('error', "#{team_name(team_id)} ist in mehreren Platzierungsspielen eingetragen, " \
                                  "die einen Platz entscheiden. Die betroffenen Plätze bleiben offen.")
      end

      # Bereiche zweier Spielgruppen dürfen sich nicht überlappen, z. B. ein
      # Spiel um Platz 5 (5–6) und eines um Platz 6 (6–7).
      ranges = entries.reject { |e| bad.include?(e.object_id) }
                      .group_by { |e| e[:source][:game_id] }
                      .values
                      .map { |game_entries| [game_entries.map { |e| e[:place_from] }.min, game_entries.map { |e| e[:place_to] }.max, game_entries] }
      ranges.combination(2).each do |(from_a, to_a, entries_a), (from_b, to_b, entries_b)|
        next if from_a == from_b && to_a == to_b # Spiele mit demselben Platz (Regel 3)
        next if to_a < from_b || to_b < from_a

        (entries_a + entries_b).each { |e| bad << e.object_id }
        @issues << issue('error', "Die Plätze #{range_label(from_a, to_a)} und #{range_label(from_b, to_b)} " \
                                  'überschneiden sich. Bitte „entscheidet Platz" der Platzierungsspiele prüfen.')
      end

      entries.reject { |e| bad.include?(e.object_id) }
    end

    # --- Regel 4: Teams ohne Platzierungsspiel ----------------------------

    def remaining_entries(entries, placement_games)
      # Solange ein platzentscheidendes Spiel noch ohne Teams ist (Finale vor dem
      # Halbfinale), steht nicht fest, wer übrig bleibt.
      return [] if placement_games.any? { |g| g.home_team_id.blank? || g.guest_team_id.blank? }

      placed_ids = entries.map { |e| e[:team_id] }.to_set
      reserved_ids = placement_games.flat_map { |g| [g.home_team_id, g.guest_team_id] }.to_set
      candidates = @teams.keys.reject { |id| placed_ids.include?(id) || reserved_ids.include?(id) }
      return [] if candidates.empty?

      taken = entries.flat_map { |e| (e[:place_from]..e[:place_to]).to_a }.to_set
      # Bereiche von Spielen, die wegen eines Widerspruchs offen bleiben, sind
      # nicht frei: Sie gehören den Teams dieser Spiele.
      placement_games.each do |game|
        count = placement_games.count { |g| g.decides_place == game.decides_place }
        taken.merge((game.decides_place..(game.decides_place + (2 * count) - 1)).to_a)
      end
      free = (1..@teams.size).reject { |p| taken.include?(p) }

      if free.size != candidates.size
        @issues << issue('error', "#{candidates.size} Teams ohne Platzierungsspiel, aber #{free.size} freie Plätze. " \
                                  'Diese Plätze bleiben offen.')
        return []
      end

      rows = group_rows
      missing = candidates.reject { |id| rows.key?(id) }
      if missing.any?
        @issues << issue('error', "Für #{missing.map { |id| team_name(id) }.join(', ')} gibt es keinen Gruppenplatz. " \
                                  'Diese Plätze bleiben offen.')
        return []
      end

      provisional = @group_games.any? { |g| !g.ended }
      blocks = ranked_blocks(candidates.map { |id| rows[id] })

      index = 0
      blocks.flat_map do |block|
        places = free[index, block.size]
        index += block.size
        block.map do |row|
          {
            team_id: row[:team_id],
            place_from: places.first,
            place_to: places.last,
            provisional: provisional,
            under_reserve: false,
            source: { kind: 'group', group_name: row[:group_name], position: row[:position] }
          }
        end
      end
    end

    # Zeile je Team aus der Gruppentabelle, mit Gruppenname.
    def group_rows
      @league.grouped_table.values.each_with_object({}) do |group, rows|
        Array(group[:table]).each do |row|
          rows[row[:team_id]] = row.merge(group_name: group[:name])
        end
      end
    end

    # Blöcke gleich gewerteter Teams, bestes zuerst. Ein Block mit mehr als einem
    # Team teilt sich die Plätze.
    def ranked_blocks(rows)
      by_position = rows.group_by { |r| r[:position] }.sort.map(&:last)
      return by_position.map { |block| block.sort_by { |r| r[:team_name].to_s } } if tiebreak == 'shared'

      by_position.flat_map do |block|
        block.group_by { |r| compare_key(r) }
             .sort_by(&:first).reverse
             .map { |_, same| same.sort_by { |r| r[:team_name].to_s } }
      end
    end

    # Punkte, Tordifferenz und Tore je Spiel. Je Spiel, damit ungleich große
    # Gruppen einander nicht verzerren. Rational statt Float, damit Gleichstand
    # auch wirklich als gleich erkannt wird.
    def compare_key(row)
      games = row[:games].to_i
      return [0, 0, 0] if games.zero?

      [Rational(row[:points].to_i, games), Rational(row[:goals_diff].to_i, games), Rational(row[:goals_scored].to_i, games)]
    end

    def tiebreak
      @league.final_standing_tiebreak.presence || 'shared'
    end

    # --- Ausgabe ----------------------------------------------------------

    # Sortierte Einträge mit Teamdaten, ergänzt um offene Plätze (ohne Team).
    def with_open_places(entries)
      covered = entries.flat_map { |e| (e[:place_from]..e[:place_to]).to_a }.to_set
      open = (1..@teams.size).reject { |p| covered.include?(p) }.map do |p|
        { team_id: nil, place_from: p, place_to: p, provisional: false, under_reserve: false, source: nil }
      end

      (entries.map { |e| e.merge(@teams.fetch(e[:team_id], {})) } + open)
        .sort_by { |e| [e[:place_from], e[:place_to], e[:team_name].to_s] }
        .map { |e| e.merge(place_label: range_label(e[:place_from], e[:place_to])) }
    end

    def complete?(places)
      places.any? &&
        places.all? { |p| p[:team_id].present? && !p[:provisional] } &&
        @issues.none? { |i| i[:level] == 'error' }
    end

    def range_label(from, to)
      from == to ? "#{from}." : "#{from}.–#{to}."
    end

    def team_name(team_id)
      @teams.dig(team_id, :team_name) || "Team #{team_id}"
    end

    def issue(level, message)
      { level: level, message: message }
    end
  end
end
