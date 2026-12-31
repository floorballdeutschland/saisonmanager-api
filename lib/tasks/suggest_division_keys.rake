# lib/tasks/suggest_division_keys.rake
#
# Vorschlag für die Liga-Kennung (api#891 Abschnitt 6): Staffeln derselben Liga
# tragen dieselbe Kennung (z. B. 2. FBL Nord/West und Süd/Ost). Vorgeschlagen
# werden Gruppen von Hauptrunden im Modus Liga desselben Spielbetriebs mit
# gleicher Ligaklasse, Altersklasse, Feldgröße und `female`. Ligen derselben
# Klasse in VERSCHIEDENEN Spielbetrieben (RL Nord / RL NRW) sind verschiedene
# Ligen und bekommen keinen gemeinsamen Vorschlag.
#
# Ligen mit Kennung bleiben unverändert. Erst den Probelauf mit der SBK
# durchsehen; was nicht passt, über AUSLASSEN=Liga-ID,… weglassen.
#
# Aufruf: rake leagues:suggest_division_keys SEASON=18           (Probelauf)
#         rake leagues:suggest_division_keys SEASON=18 APPLY=1   (schreibt)
namespace :leagues do
  desc 'Liga-Kennung für Staffeln vorschlagen (SEASON=…, APPLY=1 schreibt, AUSLASSEN=IDs)'
  task suggest_division_keys: :environment do
    season = ENV['SEASON'].presence || Setting.current_season_id.to_s
    apply = ENV['APPLY'] == '1'
    skip = ENV['AUSLASSEN'].to_s.split(',').map(&:to_i).to_set

    leagues = League.unscoped.where(season_id: season, legacy_league: [false, nil], continuation_type: nil,
                                    league_modus: 'league')
                    .where.not(league_class_id: [nil, ''])
                    .reject { |l| skip.include?(l.id) }
    groups = leagues.group_by do |l|
      [l.game_operation_id, l.league_class_id.to_s.downcase, l.age_group.to_s, l.field_size.to_s, l.female ? 1 : 0]
    end

    puts apply ? '*** SCHREIBEN (APPLY=1) ***' : '--- Probelauf, es wird nichts geschrieben ---'
    written = 0
    groups.each do |(go_id, klass, age, field, female), members|
      next if members.size < 2

      key = [klass, age.parameterize.presence, field.downcase.presence].compact.join('-')
      key = "#{key}-damen" if female == 1 && !key.include?('damen')
      puts "GO #{go_id} #{klass} #{age} #{field}: Kennung „#{key}“"
      members.sort_by(&:id).each do |l|
        state = l.division_key.present? ? "unverändert (#{l.division_key})" : 'neu'
        puts "  Liga #{l.id} #{l.name} – #{state}"
        next if l.division_key.present? || !apply

        l.update_columns(division_key: key)
        written += 1
      end
    end
    puts "Geschrieben: #{written}#{apply ? '' : ' (Probelauf)'}"
  end
end
