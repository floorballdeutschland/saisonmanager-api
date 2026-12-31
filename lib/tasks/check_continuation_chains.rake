# lib/tasks/check_continuation_chains.rake
#
# Leseprüfung der Fortführungen einer Saison (#1079), vor licenses:mark_copies
# und für die SBK als Kontrolle. Schreibt nichts.
#
#   A  Ketten mit drei oder mehr Stufen (Hauptrunde → Zwischenrunde → …)
#   B  Gespeicherte Kette endet woanders als die Kette mit Heuristik: Antrag und
#      Sperren folgen der gespeicherten, mark_copies der vollständigen (ohne F)
#   C  Eigene Mannschaften einer Fortführung ohne Zuordnung: Sie gelten als
#      eigene Hauptrunde. Als „neu, ohne Vorrunde“ gekennzeichnete fehlen hier.
#   D  Lizenzen, die mark_copies überspringt: Die Person hat in der Kette
#      Lizenzen, aber keine erteilte
#   E  Ligen, deren Name nach Fortführung klingt, ohne Art oder ohne Quellligen
#   F  Zwei Mannschaften eines Vereins in derselben Fortführung auf demselben
#      Vorrundenteam (nur Heuristik): mark_copies lässt sie aus
#
# Aufruf: rake leagues:check_continuation_chains SEASON=18
namespace :leagues do
  desc 'Fortführungsketten einer Saison prüfen (SEASON=…, schreibt nichts)'
  task check_continuation_chains: :environment do
    season = (ENV['SEASON'].presence || Setting.current_season_id).to_s
    leagues = League.unscoped.where(season_id: season).index_by(&:id)
    marker = LicenseCopyMarker.new(season)
    teams = Team.where(league_id: leagues.keys).includes(:league, :preround_team).to_a
    label = ->(t) { "Team #{t.id} #{t.name} (Liga #{t.league_id} #{t.league&.name})" }
    kind_label = { stored: 'gespeichert', heuristic: 'Heuristik' }
    section = lambda do |key, title, rows|
      puts
      puts "#{key}  #{title}: #{rows.size}"
      rows.first(60).each { |r| puts "  #{r}" }
      puts "  … und #{rows.size - 60} weitere" if rows.size > 60
    end

    ambiguous_ids = marker.ambiguous.to_set(&:id)
    multi = []
    mismatch = []
    unmapped = Hash.new { |h, k| h[k] = [] }
    teams.each do |team|
      lg = team.league
      next if lg.nil? || lg.preround_league_ids.empty? || team.without_preround?

      steps = team.preround_chain_steps
      if steps.size == 1
        unmapped[lg.id] << "#{team.id} #{team.name}"
        next
      end
      if steps.size >= 3
        multi << steps.map { |t, how| how ? "← [#{kind_label[how]}] #{label.call(t)}" : label.call(t) }.join(' ')
      end
      stored_root = team.stored_main_round_team
      next if stored_root.id == steps.last.first.id || ambiguous_ids.include?(team.id)

      mismatch << "#{label.call(team)}: Antrag an Team #{stored_root.id}, mark_copies nimmt Team #{steps.last.first.id}"
    end

    skipped = []
    unless marker.chains.empty?
      Player.where.not(licenses: nil).find_each do |player|
        list = []
        marker.mark(Array(player.licenses).deep_dup, list)
        list.each { |l| skipped << "Spieler #{player.id}: Lizenz an Team #{l['team_id']}" }
      end
    end

    named = leagues.values.select { |l| l.name.to_s.match?(League::CONTINUATION_NAME_PATTERN) }
    suspicious = named.filter_map do |l|
      missing = []
      missing << 'ohne Art' if l.continuation_type.blank?
      missing << 'ohne Quellligen' if l.preround_league_ids.empty? && !%w[dm trophy].include?(l.continuation_type.to_s)
      "Liga #{l.id} #{l.name}: #{missing.join(', ')}" if missing.any?
    end

    puts "Leseprüfung Fortführungsketten, Saison #{season} (schreibt nichts)"
    section.call('A', 'Ketten mit drei oder mehr Stufen', multi)
    section.call('B', 'Gespeicherte Kette endet woanders als die Kette mit Heuristik', mismatch)
    section.call('C', 'Eigene Mannschaften einer Fortführung ohne Zuordnung (gelten als eigene Hauptrunde)',
                 unmapped.map { |lid, list| "Liga #{lid} #{leagues[lid]&.name}: #{list.join(', ')}" })
    puts "   (#{unmapped.values.sum(&:size)} Mannschaften)" if unmapped.any?
    section.call('D', 'Lizenzen, die mark_copies überspringt (keine erteilte Lizenz in der Kette)', skipped)
    section.call('E', 'Name klingt nach Fortführung, ohne Art oder Quellligen', suspicious)
    section.call('F', 'Zwei Mannschaften eines Vereins auf demselben Vorrundenteam (mark_copies lässt sie aus)',
                 marker.ambiguous.map { |t| label.call(t) })
  end
end
