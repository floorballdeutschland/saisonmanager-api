# frozen_string_literal: true

# lib/tasks/legacy_rebuild_events.rake
#
# #936: Baut die Ereignisse der Alt-Saisons 2010/11–2013/14 aus den JSON-Bundles neu
# auf (LegacyImport::Transformer.build_events) und schreibt NUR `games.events`.
#
# Bewusst kein Neuimport über legacy:bundle/legacy:dir: Der setzt per `upsert` alle
# Attribute von Ligen, Teams, Spieltagen und Spielen neu, auch die Aufstellungen.
# Was seit dem Import am Bestand korrigiert wurde (Spieler-Zusammenführungen,
# umbenannte Teams), ginge dabei verloren. Hier ändert sich nur, was der Fehler
# betraf: Reihenfolge (`row`), Spielstand an Strafen und die Zuordnung der Tore.
#
# Zuordnung über die legacy_ref des Spiels ("G:<verband>:<saison>:<id_begegnung>"),
# dieselbe, die der Import vergibt. Spiele ohne Treffer werden gezählt, nicht angelegt.
# Ein Bundle braucht dafür nur `verband`, `season` und `leagues[].ereignis`; für
# NWUV 2013/14 genügt deshalb ein Export allein der Ereignistabelle.
#
# SICHER PER DEFAULT: Probelauf mit Bericht. Schreiben erst mit WRITE=1.
#   rake legacy:rebuild_events DIR=/app/tmp/legacy              # alle Bundles, Probelauf
#   rake legacy:rebuild_events BUNDLE=/app/tmp/legacy/fvd_2013_2014_bundle.json
#   rake legacy:rebuild_events DIR=/app/tmp/legacy WRITE=1      # schreibt
#
# Die Bundles erzeugt lib/tasks/legacy_import/export_bundle.sh aus den MariaDB-Dumps
# (Quelle siehe docs/legacy_import_2010-2014.md).

namespace :legacy do
  desc '#936: Ereignisse der Alt-Saisons aus den Bundles neu aufbauen (Probelauf; WRITE=1 schreibt)'
  task rebuild_events: :environment do
    require 'json'

    files = ENV['BUNDLE'].present? ? [ENV['BUNDLE']] : Dir.glob(File.join(ENV.fetch('DIR'), '*_bundle.json')).sort
    abort 'Keine Bundles gefunden (BUNDLE=… oder DIR=… setzen)' if files.empty?

    write = ENV['WRITE'] == '1'
    puts write ? 'WRITE: schreibt games.events' : 'PROBELAUF: schreibt nichts'
    stats = Hash.new(0)

    files.each do |file|
      bundle = JSON.parse(File.read(file))
      LegacyRebuildEvents.new(bundle, write:, stats:).run
    end

    puts "\nSpiele geprüft: #{stats[:checked]}, ohne Treffer in der DB: #{stats[:missing]}, " \
         "unverändert: #{stats[:unchanged]}, #{write ? 'geändert' : 'würden geändert'}: #{stats[:changed]}"
    puts "  davon Endergebnis anders: #{stats[:result_changed]}, Drittel anders: #{stats[:periods_changed]}, " \
         "Tore anders zugeordnet: #{stats[:goals_reassigned]} in #{stats[:games_reassigned]} Spielen"
    puts "Übersprungen: seit Import bearbeitet #{stats[:edited]}, außerhalb Saison 2–5 #{stats[:out_of_scope]}, " \
         "Fehler beim Speichern #{stats[:errors]}"
  end
end

# Ein Bundle (Verband × Saison) abarbeiten. Als Klasse statt als Methoden im
# Namespace, damit die Hilfsmethoden nicht als globale Rake-DSL-Methoden landen.
class LegacyRebuildEvents
  def initialize(bundle, write:, stats:)
    @verband = bundle['verband']
    @season = bundle['season']
    @leagues = bundle['leagues'] || []
    @write = write
    @stats = stats
  end

  # Über die EREIGNISSE, nicht über die Begegnungen: Ein Spiel, zu dem die Quelle
  # keine Ereignisse hat, wird nie angefasst und damit auch nie leer überschrieben.
  # Und NWUV 2013/14 lässt sich so abdecken, obwohl dort die Tabelle `begegnung`
  # im Dump fehlt (siehe reconstruct_nwuv_2013_2014.py): Die Ereignisse tragen
  # ihre id_begegnung, und mehr braucht die legacy_ref nicht.
  def run
    @leagues.each do |entry|
      (entry['ereignis'] || []).group_by { |e| e['id_begegnung'].to_i }.each do |id_begegnung, rows|
        rebuild(id_begegnung, rows)
      end
    end
  end

  private

  # Nur diese Schlüssel korrigiert der Lauf. Alles andere am Ereignis bleibt, wie es ist,
  # vor allem die historischen Strafbezeichnungen, die events:freeze_imported_penalty_labels
  # (#155) nachträglich eingefroren hat (penalty_mapping, penalty_name, …). Ein
  # Ersetzen des ganzen Arrays hätte sie gelöscht, und die Strafen der Altsaisons
  # stünden wieder mit dem heutigen Katalog da.
  CORRECTED_KEYS = %w[row home_goals guest_goals event_team home_number guest_number
                      home_assist guest_assist].freeze
  # Was aus der Quelle stammt und der Fehler nicht betraf. Weicht es ab, wurde das
  # Spiel seit dem Import im Saisonmanager bearbeitet.
  ORIGIN_KEYS = %w[id period time event_type penalty_id penalty_code_id].freeze
  # Der fehlerhafte Import betraf nur die Saisons 2010/11–2013/14 (season_id 2–5,
  # als Text gespeichert, deshalb aufgezählt).
  LEGACY_SEASONS = %w[2 3 4 5].freeze

  def rebuild(id_begegnung, rows)
    @stats[:checked] += 1
    game = Game.find_by(legacy_ref: "G:#{@verband}:#{@season}:#{id_begegnung}")
    return @stats[:missing] += 1 unless game
    return skip(game, :out_of_scope, 'nicht Saison 2–5 oder kein Altspiel') unless in_scope?(game)

    alt = Array(game.events)
    neu = merge(alt, LegacyImport::Transformer.build_events(rows))
    # Schon korrigiert (zweiter Lauf): nichts zu tun. Erst danach der Schutz, sonst
    # hielte er ein korrigiertes Spiel für bearbeitet.
    return @stats[:unchanged] += 1 if core(neu, ORIGIN_KEYS + CORRECTED_KEYS) == core(alt, ORIGIN_KEYS + CORRECTED_KEYS)

    # Games führen kein PaperTrail: Ein von Hand korrigiertes Spiel wäre nach dem
    # Überschreiben unwiederbringlich. Deshalb nur Spiele, die noch genau so stehen,
    # wie der alte Import sie geschrieben hat.
    return skip(game, :edited, 'seit dem Import bearbeitet, übersprungen') unless unchanged_since_import?(alt, rows)

    @stats[:changed] += 1
    report(game, neu)
    write(game, neu) if @write
  end

  def in_scope?(game)
    game.legacy && LEGACY_SEASONS.include?(game.game_day&.league&.season_id.to_s)
  end

  def skip(game, key, grund)
    @stats[key] += 1
    puts "  Spiel #{game.id} (#{game.legacy_ref}): #{grund}"
  end

  def write(game, neu)
    game.update!(events: neu)
  rescue ActiveRecord::RecordInvalid => e
    # Ein einzelnes Spiel mit einem anderen Validierungsproblem darf den Lauf nicht
    # abbrechen; ein zweiter Lauf setzt idempotent wieder an.
    @stats[:errors] += 1
    puts "  Spiel #{game.id}: nicht gespeichert (#{e.message})"
  end

  # Die neuen Werte über die vorhandenen Ereignisse legen, Zuordnung über die id.
  # Die Nummern-Schlüssel der Gegenseite fallen dabei weg, wenn das Tor umgehängt wird.
  def merge(alt, neu)
    by_id = alt.index_by { |e| e['id'].to_s }
    neu.map do |n|
      basis = (by_id[n['id'].to_s] || n.slice(*ORIGIN_KEYS)).deep_dup.except(*CORRECTED_KEYS)
      basis.merge(n.slice(*CORRECTED_KEYS))
    end
  end

  # Steht das Spiel noch so, wie der Import vor #936 es geschrieben hat? Verglichen
  # werden Herkunft und alle Werte, die der alte Transformer erzeugt hat.
  def unchanged_since_import?(alt, rows)
    keys = ORIGIN_KEYS + (CORRECTED_KEYS - ['row'])
    core(alt, keys) == core(old_import_events(rows), keys)
  end

  def core(events, keys)
    events.map { |e| keys.to_h { |k| [k, e[k]&.to_s] } }.sort_by { |e| e['id'].to_i }
  end

  # Der Transformer vor #936, nachgebaut, um den unberührten Importstand zu erkennen.
  def old_import_events(rows)
    prev_home = 0
    prev_guest = 0
    rows.sort_by { |e| e['zeile'].to_i }.map do |e|
      home_goals = e['tore_team1'].to_i
      guest_goals = e['tore_team2'].to_i
      penalty = e['id_strafe'].to_i.positive?
      team = LegacyImport::Transformer.event_team(penalty:, row: e, home_goals:, guest_goals:,
                                                  prev_home:, prev_guest:)
      event = { 'id' => e['id_ereignis'], 'period' => e['periode'], 'time' => e['zeit'],
                'home_goals' => home_goals, 'guest_goals' => guest_goals, 'event_team' => team,
                'event_type' => penalty ? 'penalty' : 'goal' }
      side = team == 'home' ? %w[nr_team1 ass_team1 home] : %w[nr_team2 ass_team2 guest]
      event["#{side[2]}_number"] = e[side[0]].to_i if e[side[0]].to_i.positive?
      event["#{side[2]}_assist"] = e[side[1]].to_i if e[side[1]].to_i.positive?
      if penalty
        event['penalty_id'] = LegacyImport::Vocab::STRAFE_TO_PENALTY_ID[e['id_strafe'].to_i]
        event['penalty_code_id'] = e['id_strafcode'].to_i if e['id_strafcode'].to_i.positive?
      end
      prev_home = home_goals
      prev_guest = guest_goals
      event
    end
  end

  def report(game, neu)
    vorher = game.result
    # Mit dem Spieltag, sonst fehlt Forfait-Spielen die Liga für forfait_result.
    nachher = Game.new(legacy: true, forfait: game.forfait, game_day: game.game_day,
                       forfait_home_goals: game.forfait_home_goals, forfait_guest_goals: game.forfait_guest_goals,
                       events: neu).result
    umgehaengt = reassigned_goals(game.events, neu)

    ergebnis_anders = vorher && nachher &&
                      vorher.values_at(:home_goals, :guest_goals) != nachher.values_at(:home_goals, :guest_goals)
    drittel_anders = vorher && nachher &&
                     vorher.values_at(:home_goals_period, :guest_goals_period) !=
                     nachher.values_at(:home_goals_period, :guest_goals_period)
    @stats[:result_changed] += 1 if ergebnis_anders
    @stats[:periods_changed] += 1 if drittel_anders
    @stats[:goals_reassigned] += umgehaengt
    @stats[:games_reassigned] += 1 if umgehaengt.positive?
    return unless ergebnis_anders || drittel_anders || umgehaengt.positive?

    puts format('  Spiel %<id>d (%<ref>s): %<vorher>s → %<nachher>s, %<tore>d Tore umgehängt',
                id: game.id, ref: game.legacy_ref, vorher: score(vorher), nachher: score(nachher), tore: umgehaengt)
  end

  def reassigned_goals(alt, neu)
    alt_team = Array(alt).to_h { |e| [e['id'].to_s, e] }
    neu.count do |e|
      next false unless e['event_type'] == 'goal'

      vorher = alt_team[e['id'].to_s]
      vorher && vorher['event_team'] != e['event_team']
    end
  end

  def score(result)
    return '–' unless result

    "#{result[:home_goals]}:#{result[:guest_goals]} (#{result[:home_goals_period].join('/')} | " \
      "#{result[:guest_goals_period].join('/')})"
  end
end
