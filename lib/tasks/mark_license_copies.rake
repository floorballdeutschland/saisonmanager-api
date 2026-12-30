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
# Gekennzeichnet wird eine Lizenz L an Team T, wenn
#   - T eine Fortführung ist (Team#main_round_team ist ein anderes Team M),
#   - die Person in derselben Saison eine Lizenz S an M hat, die selbst keine
#     Kopie ist, und
#   - L noch keine Kopie ist.
# L bekommt `copied_from_license_id` = ID von S; Verlauf und Status bleiben.
#
# Aufruf: rake licenses:mark_copies SEASON=18          (Probelauf, schreibt nichts)
#         rake licenses:mark_copies SEASON=18 APPLY=1  (schreibt, je Profil unter Sperre)
namespace :licenses do
  desc 'Lizenzen in Fortführungen als Kopien der Hauptrundenlizenz kennzeichnen (SEASON=…, APPLY=1 schreibt)'
  task mark_copies: :environment do
    season = (ENV['SEASON'].presence || Setting.current_season_id).to_s
    apply = ENV['APPLY'] == '1'
    teams = Team.joins(:league).where(leagues: { season_id: season }).to_a
    main_of = teams.to_h { |t| [t.id, t.main_round_team&.id] }.reject { |id, main| main.nil? || main == id }
    puts "#{apply ? '' : '[PROBELAUF] '}Saison #{season}: #{main_of.size} Fortführungsteams"

    mark = lambda do |licenses, skipped = nil|
      found = []
      licenses.each do |l|
        next unless l.is_a?(Hash) && l['season_id'].to_s == season && l[License::COPIED_FROM_KEY].blank?

        main_id = main_of[l['team_id'].to_i]
        next unless main_id

        # Quelle nur eine erteilte Hauptrundenlizenz (die jüngste): Einer
        # abgelehnten oder beantragten folgte die Kopie beim nächsten Speichern
        # in deren Status (PlayerLicenseCopies). Ohne erteilte Quelle bleibt
        # die Lizenz eigene und wird gemeldet.
        source = licenses.reverse.find do |s|
          s.is_a?(Hash) && s['team_id'].to_i == main_id && s['season_id'].to_s == season &&
            s[License::COPIED_FROM_KEY].blank? && Player.license_entry_id(s) &&
            LicenseEffectiveStatus.base_status_id(s) == License::APPROVED
        end
        unless source
          if licenses.any? { |s| s.is_a?(Hash) && s['team_id'].to_i == main_id && s['season_id'].to_s == season }
            skipped&.<<(l)
          end
          next
        end

        l[License::COPIED_FROM_KEY] = Player.license_entry_id(source).to_s
        found << [l, source]
      end
      found
    end

    counts = Hash.new(0)
    examples = []
    scope = main_of.empty? ? Player.none : Player.where.not(licenses: nil)
    scope.find_each do |player|
      skipped = []
      found = mark.call(Array(player.licenses).deep_dup, skipped)
      skipped.each { |l| examples << "Spieler #{player.id}: Team #{l['team_id']} übersprungen (keine erteilte Hauptrundenlizenz)" }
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
        player.update_columns(licenses: fresh) if mark.call(fresh).any?
      end
    end

    puts "Profile: #{counts[:players]}, Kopien: #{counts[:copies]}, davon schon einmal erteilt: #{counts[:billed]}, " \
         "übersprungen: #{counts[:skipped]}"
    examples.first(40).each { |e| puts "  #{e}" }
    puts 'Nichts geschrieben. Zum Schreiben APPLY=1 setzen.' unless apply
  end
end
