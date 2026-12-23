# lib/tasks/normalize_license_ids.rake
#
# Eindeutige Lizenz-IDs je Profil (api#1065, Vorarbeit zu #891).
#
#   1. Altschlüssel `_id` → `id`: Der Wert wird übernommen, nicht neu vergeben. An
#      ihm können Lizenzdokumente und die Rückabwicklung eines Merges hängen.
#   2. Ein leerer `_id`-Schlüssel neben einer `id` wird entfernt (Rest aus
#      `meta_user_license_change`, der `_id` auf nil setzt statt ihn zu löschen).
#   3. Doppelte IDs im selben Profil: Der erste Eintrag behält die ID, jeder weitere
#      bekommt eine neue. Prüflauf 19.12.2026: kein Fall im Bestand.
#   4. Einträge ohne jede ID bekommen eine neue (19.12.2026: keiner).
#
# Geschrieben wird mit update_columns: ohne Validierung, ohne PaperTrail-Welle über
# 28.000 Profile und ohne Rückwirkungen späterer Callbacks (#891).
#
# Aufruf: rake licenses:normalize_ids            (Probelauf, schreibt nichts)
#         rake licenses:normalize_ids APPLY=1    (schreibt)
namespace :licenses do
  desc 'Lizenz-IDs je Profil vereinheitlichen: _id → id, Dubletten und fehlende IDs neu (APPLY=1 schreibt)'
  task normalize_ids: :environment do
    apply = ENV['APPLY'] == '1'
    counts = Hash.new(0)
    conflicts = []
    examples = []

    Player.where.not(licenses: nil).find_each do |player|
      lics = Array(player.licenses)
      seen = Set.new
      changed = false

      lics.each do |l|
        next unless l.is_a?(Hash)

        if l['id'].blank? && l['_id'].present?
          l['id'] = l.delete('_id')
          counts[:moved] += 1
          changed = true
        elsif l.key?('_id')
          if l['_id'].blank? || l['_id'] == l['id']
            l.delete('_id')
            counts[:dropped_empty] += 1
            changed = true
          else
            conflicts << "Spieler #{player.id}: id #{l['id'].to_s[0, 8]} und _id #{l['_id'].to_s[0, 8]} verschieden"
          end
        end

        if l['id'].blank?
          l['id'] = SecureRandom.uuid
          counts[:new_missing] += 1
          changed = true
        elsif seen.include?(l['id'])
          old = l['id']
          l['id'] = SecureRandom.uuid
          counts[:new_duplicate] += 1
          examples << "Spieler #{player.id}: doppelte ID #{old.to_s[0, 8]} → #{l['id'][0, 8]} (Team #{l['team_id']}, Saison #{l['season_id']})"
          changed = true
        end
        seen << l['id']
      end

      next unless changed

      counts[:players] += 1
      player.update_columns(licenses: lics) if apply
    end

    puts "#{apply ? '' : '[PROBELAUF] '}Profile geändert: #{counts[:players]}"
    puts "  _id → id übernommen:        #{counts[:moved]}"
    puts "  leere _id entfernt:          #{counts[:dropped_empty]}"
    puts "  neue ID (doppelt im Profil): #{counts[:new_duplicate]}"
    puts "  neue ID (fehlte):            #{counts[:new_missing]}"
    puts "  Konflikte (id ≠ _id, unverändert): #{conflicts.size}"
    (examples + conflicts).first(30).each { |e| puts "    #{e}" }
    puts 'Nichts geschrieben. Zum Schreiben APPLY=1 setzen.' unless apply
  end
end
