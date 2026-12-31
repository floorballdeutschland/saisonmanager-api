# lib/tasks/mark_license_copies.rake
#
# Alte Lizenzen in Fortführungen als Kopien kennzeichnen (api#891 Abschnitt 7,
# Pflicht vor der nächsten Abrechnung; Review 23.12.2026).
#
# Bis #891 beantragte ein Verein für die Fortführung (Playoff, Platzierung …)
# eine eigene Lizenz, obwohl es dieselbe Lizenz ist wie in der Hauptrunde. Seit
# #891 ist sie eine Kopie (`copied_from_license_id`): keine eigene Rolle, keine
# Gebühr, folgt dem Status der Quelle. Ohne Kennzeichnung rechnete die
# Abrechnung die alten Fälle doppelt ab.
#
# Welche Lizenz Kopie wird und welche Quelle sie bekommt, steht in
# LicenseCopyMarker: Quelle ist die erteilte eigene Lizenz an der Stufe der
# Kette, die der Hauptrunde am nächsten liegt, auch in einer Zwischenrunde
# (#1079). Verlauf und Status der Kopie bleiben.
#
# Aufruf: rake licenses:mark_copies SEASON=18          (Probelauf, schreibt nichts)
#         rake licenses:mark_copies SEASON=18 APPLY=1  (schreibt, je Profil unter Sperre)
namespace :licenses do
  desc 'Lizenzen in Fortführungen als Kopien der Hauptrundenlizenz kennzeichnen (SEASON=…, APPLY=1 schreibt)'
  task mark_copies: :environment do
    season = (ENV['SEASON'].presence || Setting.current_season_id).to_s
    apply = ENV['APPLY'] == '1'
    marker = LicenseCopyMarker.new(season)
    puts "#{apply ? '' : '[PROBELAUF] '}Saison #{season}: #{marker.continuation_team_count} Fortführungsteams"
    unless marker.ambiguous.empty?
      puts "Nicht gekennzeichnet, Zuordnung nötig (zwei Mannschaften eines Vereins auf demselben Vorrundenteam): " \
           "#{marker.ambiguous.size}"
      marker.ambiguous.each { |t| puts "  Team #{t.id} #{t.name} (Liga #{t.league_id})" }
    end

    counts = Hash.new(0)
    examples = []
    scope = marker.chains.empty? ? Player.none : Player.where.not(licenses: nil)
    scope.find_each do |player|
      skipped = []
      found = marker.mark(Array(player.licenses).deep_dup, skipped)
      skipped.each { |l| examples << "Spieler #{player.id}: Team #{l['team_id']} übersprungen (keine erteilte Lizenz in der Kette)" }
      counts[:skipped] += skipped.size
      next if found.empty?

      counts[:players] += 1
      found.each do |l, source|
        counts[:copies] += 1
        counts[:billed] += 1 if License.ever_approved?(l)
        examples << "Spieler #{player.id}: Team #{l['team_id']} → Kopie von Team #{source['team_id']}" \
                    "#{' (war erteilt)' if License.ever_approved?(l)}"
      end
      next unless apply

      player.with_lock do
        fresh = Array(player.licenses).deep_dup
        player.update_columns(licenses: fresh) if marker.mark(fresh).any?
      end
    end

    puts "Profile: #{counts[:players]}, Kopien: #{counts[:copies]}, davon schon einmal erteilt: #{counts[:billed]}, " \
         "übersprungen: #{counts[:skipped]}"
    examples.first(40).each { |e| puts "  #{e}" }
    puts 'Nichts geschrieben. Zum Schreiben APPLY=1 setzen.' unless apply
  end
end
