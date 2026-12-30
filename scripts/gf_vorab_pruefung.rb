# frozen_string_literal: true

# Prüflauf VOR dem Deployment von api#891 (läuft gegen den alten Stand, nutzt
# nur Methoden, die es dort schon gibt). Meldet die Zustände, die die SBK vor
# dem Deployment bereinigen soll:
#
#   - zwei (oder mehr) erteilte Ligalizenzen ohne Rolle im selben Wettbewerb
#   - Erstlizenz neben einer erteilten Ligalizenz ohne Rolle
#   - Zweitlizenz neben einer erteilten Ligalizenz ohne Rolle
#
# Ligenwettbewerb = GF-Erwachsene (`gf_adult?`) im Modus Liga oder Playoff, ohne
# DM und Trophy; Wettbewerb = Saison + `female`. Nur Anzeige, schreibt nichts.
# Die Ausgabe enthält Personen-IDs: nicht in Issues übernehmen.
#
# Aufruf: rails runner /app/tmp/gf_vorab_pruefung.rb   (SEASON_ID=18 optional)

season_id = (ENV['SEASON_ID'].presence || Setting.current_season_id).to_s
leagues = League.where(season_id:).select(&:gf_adult?).index_by(&:id)
teams = Team.where(league_id: leagues.keys).to_a.index_by(&:id)
league_of = ->(l) { leagues[teams[l['team_id'].to_i]&.league_id] }
in_league = lambda do |l|
  league = league_of.call(l)
  next false unless league
  next false if league.respond_to?(:continuation_type) && %w[dm trophy].include?(league.continuation_type.to_s)

  %w[league playoff].include?(league.league_type.to_s)
end
approved = ->(l) { LicenseEffectiveStatus.base_status_id(l) == License::APPROVED }
copy = ->(l) { l['copied_from_license_id'].present? }

counts = Hash.new(0)
puts "Prüflauf Saison #{season_id} (nur Anzeige)"
Player.where('licenses::text LIKE ?', '%team_id%').find_each do |player|
  lics = Array(player.licenses).select do |l|
    l.is_a?(Hash) && l['season_id'].to_s == season_id && teams.key?(l['team_id'].to_i) &&
      in_league.call(l) && approved.call(l) && !copy.call(l)
  end
  lics.group_by { |l| league_of.call(l).female ? 'Damen' : 'Herren' }.each do |comp, comp_lics|
    erst = comp_lics.count { |l| l['gf_role'] == 'erstlizenz' }
    zweit = comp_lics.count { |l| l['gf_role'] == 'zweitlizenz' }
    ohne = comp_lics.select { |l| l['gf_role'].blank? }
    next if ohne.empty? || comp_lics.size < 2

    key = if erst.positive? then :erst_neben_ohne
          elsif zweit.positive? then :zweit_neben_ohne
          else :zwei_ohne_rolle
          end
    counts[key] += 1
    names = comp_lics.map { |l| "#{teams[l['team_id'].to_i]&.name} (#{l['gf_role'] || 'ohne Rolle'})" }
    puts "#{key.to_s.ljust(18)} Spieler #{player.id} #{comp}: #{names.join(' | ')}"
  end
end
puts
puts "zwei ohne Rolle: #{counts[:zwei_ohne_rolle]}, Erst neben ohne: #{counts[:erst_neben_ohne]}, " \
     "Zweit neben ohne: #{counts[:zweit_neben_ohne]}"
