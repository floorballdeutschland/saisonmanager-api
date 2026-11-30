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

  def rebuild(id_begegnung, rows)
    @stats[:checked] += 1
    game = Game.find_by(legacy_ref: "G:#{@verband}:#{@season}:#{id_begegnung}")
    return @stats[:missing] += 1 unless game

    neu = LegacyImport::Transformer.build_events(rows)
    return @stats[:unchanged] += 1 if JSON.parse(neu.to_json) == JSON.parse(Array(game.events).to_json)

    @stats[:changed] += 1
    report(game, neu)
    game.update!(events: neu) if @write
  end

  def report(game, neu)
    vorher = game.result
    nachher = Game.new(legacy: true, forfait: game.forfait, events: neu).result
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
