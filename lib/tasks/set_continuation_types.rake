# lib/tasks/set_continuation_types.rake
#
# Setzt die Art der Fortführung (api#1065) an den vorhandenen Ligen einer Saison.
# Der Prüflauf vom 19.12.2026 hat gezeigt, dass sie sich nicht sicher aus dem Modus
# ableiten lässt; die Regeln unten decken nur eindeutige Fälle ab, alles andere wird
# gemeldet und bleibt leer, bis die SBK es in der Ligamaske setzt.
#
#   Name enthält „Trophy“                        → trophy
#   Name enthält „Deutsche Meisterschaft“        → dm
#   Name enthält „Relegation“                    → relegation
#   Modus playoff, oder Name „Playoff/Playdown“  → playoff
#   Name „Meisterrunde/Platzierung/Zwischenrunde“ mit Vorrunde → placement
#   Name „…meisterschaft“ (nicht DM) mit Vorrunde → league_championship
#
# Geschrieben wird mit Validierung und Verlauf (update!), nicht per
# update_columns (Review 23.12.2026).
#
# Eine Art, die Quellligen braucht, wird nur gesetzt, wenn die Liga welche hat;
# sonst steht sie in der Liste „ohne Quellligen“.
#
# Ligen, die die Validierung schon vorher nicht bestehen (etwa Pflichtfelder
# des GF-Wettbewerbs), werden im Probelauf und beim Schreiben gemeldet und
# übersprungen, statt den Lauf abzubrechen (#1079, Review 30.12.2026). Ligen,
# deren Name nach Fortführung klingt, die aber weder Quellligen noch eine Regel
# treffen, stehen unter „Name klingt nach Fortführung“. Am Ende steht, wie viele
# Profile der Rollenabgleich geändert hat.
#
# Aufruf: rake leagues:set_continuation_types SEASON=18          (Probelauf)
#         rake leagues:set_continuation_types SEASON=18 APPLY=1  (schreibt)
namespace :leagues do
  desc 'Art der Fortführung der Ligen einer Saison setzen (SEASON=…, APPLY=1 schreibt)'
  task set_continuation_types: :environment do
    season = ENV['SEASON'].presence || Setting.current_season_id.to_s
    apply = ENV['APPLY'] == '1'
    rows = { set: [], missing_sources: [], unclear: [], named: [], invalid: [] }
    reconciled = 0
    subscriber = ActiveSupport::Notifications.subscribe('reconciled.gf_roles') do |*, payload|
      reconciled += payload[:changed].to_i
    end

    League.unscoped.where(season_id: season, continuation_type: nil).order(:id).find_each do |league|
      name = league.name.to_s
      has_sources = league.preround_league_ids.any?
      type =
        if name.match?(/trophy/i) then 'trophy'
        elsif name.match?(/deutsche meisterschaft/i) then 'dm'
        elsif name.match?(/relegation/i) then 'relegation'
        elsif league.league_type.to_s == 'playoff' || name.match?(/play-?offs?|play-?downs?/i) then 'playoff'
        elsif has_sources && name.match?(/meisterrunde|platzierung|zwischenrunde/i) then 'placement'
        elsif has_sources && name.match?(/meisterschaft/i) then 'league_championship'
        end

      label = "Liga #{league.id} #{name} (Modus #{league.league_type.presence || '-'})"
      if type.nil?
        if has_sources || %w[playoff champ].include?(league.league_type.to_s)
          rows[:unclear] << label
        elsif name.match?(League::CONTINUATION_NAME_PATTERN)
          rows[:named] << label
        end
        next
      end
      if League::CONTINUATION_TYPES_WITH_SOURCES.include?(type) && !has_sources
        rows[:missing_sources] << "#{label} → #{type}"
        next
      end

      league.continuation_type = type
      unless league.valid?
        rows[:invalid] << "#{label} → #{type}: #{league.errors.full_messages.join('; ')}"
        next
      end

      rows[:set] << "#{label} → #{type}"
      league.save! if apply
    end
    ActiveSupport::Notifications.unsubscribe(subscriber)

    puts "#{apply ? '' : '[PROBELAUF] '}Saison #{season}"
    { set: 'gesetzt', missing_sources: 'ohne Quellligen (erst Vorrunden eintragen)',
      unclear: 'unklar (von Hand setzen)',
      named: 'Name klingt nach Fortführung, ohne Quellligen (prüfen, ggf. Vorrunden eintragen)',
      invalid: 'übersprungen, Liga nicht gültig (erst in der Ligamaske korrigieren)' }.each do |key, title|
      puts "#{title}: #{rows[key].size}"
      rows[key].each { |r| puts "  #{r}" }
    end
    puts "Rollenabgleich: #{reconciled} Profile geändert" if apply
    puts 'Nichts geschrieben. Zum Schreiben APPLY=1 setzen.' unless apply
  end
end
