# Bestandsabgleich Erst-/Zweitlizenz nach dem Deployment (api#891). Ablauf
# und Regeln: lib/tasks/gf_bestandsabgleich.rake.
class GfBestandsabgleich
  MANUAL_SOURCES = %w[assign swap correction auto].freeze
  # Gegenbuchungen schrieb der alte Schreibweg im selben Aufruf, wenige
  # Millisekunden nach dem Haupteintrag.
  COUNTERBOOKING_WINDOW = 5 # Sekunden

  attr_reader :counts

  def initialize(season_id:, user_id: nil, apply: false, skip_ids: Set.new, out: $stdout)
    @season_id = season_id.to_i
    @user_id = user_id
    @apply = apply
    @skip_ids = skip_ids
    @out = out
    @counts = Hash.new(0)
  end

  def run
    say @apply ? '*** SCHREIBEN (APPLY=1) ***' : '--- Probelauf, alles wird zurückgerollt ---'
    say "Saison #{@season_id}, Konto #{@user_id || '-'}"
    User.current_user = @user_id && User.find_by(id: @user_id)
    PaperTrail.request.whodunnit = @user_id if @user_id

    GfRoleReconciliation.without_mails do
      candidates.find_each { |player| process(player) }
    end
    summary
    counts
  ensure
    User.current_user = nil
  end

  private

  def candidates
    Player.where('EXISTS (SELECT 1 FROM jsonb_array_elements(licenses) AS l ' \
                 "WHERE l->>'season_id' = ?)", @season_id.to_s)
  end

  def process(player)
    who = "Spieler #{player.id}"
    if @skip_ids.include?(player.id)
      report_only(player, who)
      return
    end

    ActiveRecord::Base.transaction do
      player.lock!
      before = role_snapshot(player)
      edited = correct_swaps(player, who)
      create_pairs(player, who)
      if edited
        player.save!(validate: false)
      else
        player.reconcile_gf_roles!
      end
      player.reload
      print_role_changes(player, before, who)
      report_anomalies(player, who)
      raise ActiveRecord::Rollback unless @apply
    end
  end

  def report_only(player, who)
    counts[:ausgelassen] += 1
    say "AUSGELASSEN      #{who}"
    report_anomalies(player, who)
  end

  # --- 1. Tauscheinträge ------------------------------------------------------

  def correct_swaps(player, who)
    edited = false
    competitions(player).each_value do |comp|
      comp.each do |l|
        history(l).each do |h|
          next unless h['source'] == 'swap' && (t = time_of(h))
          next if manual_before_swap?(l, comp, t)

          h['source'] = 'assign'
          h['corrected_from'] = 'swap'
          h['corrected_by'] = @user_id
          h['corrected_at'] = Time.current.iso8601
          counts[:swap_korrigiert] += 1
          say "TAUSCH->ASSIGN   #{who}: Lizenz #{l['id']}, Eintrag vom #{t.to_date}"
          edited = true
        end
      end
    end
    edited
  end

  def manual_before_swap?(license, comp, time)
    own = last_before(license, time)
    return true if own && own['gf_role'].present? && MANUAL_SOURCES.include?(own['source'])

    comp.any? do |o|
      next false if o.equal?(license)

      rebooked = history(o).any? do |oh|
        (ot = time_of(oh)) && oh['source'] == 'auto' && (ot - time).abs <= COUNTERBOOKING_WINDOW
      end
      prev = last_before(o, time)
      rebooked && prev && prev['gf_role'].present? && MANUAL_SOURCES.include?(prev['source'])
    end
  end

  # --- 2. Paare ---------------------------------------------------------------

  def create_pairs(player, who)
    competitions(player).each_key do |season_id, female|
      next if player.gf_active_pair(season_id, female)

      approved = player.gf_league_licenses(season_id, female)
      next unless approved.size == 2

      erst = approved.find { |l| l['gf_role'] == 'erstlizenz' }
      zweit = approved.find { |l| l['gf_role'] == 'zweitlizenz' }
      next unless erst && zweit

      pair = build_pair(player, erst, zweit, season_id, female)
      swaps = (history(erst) + history(zweit)).select { |h| h['source'] == 'swap' }
      swaps.each do |h|
        pair.record_event!('swap', created_by: h['created_by'], reason: 'legacy',
                                   data: { 'created_at' => h['created_at'] })
      end
      counts[:paare] += 1
      counts[:tausche] += swaps.size
      say "PAAR             #{who}: #{female ? 'Damen' : 'Herren'}, Tausche #{swaps.size}"
      report_sham_swaps(player, swaps, who)
    end
  end

  def build_pair(player, erst, zweit, season_id, female)
    erst_team = player.gf_team_of(erst)
    zweit_team = player.gf_team_of(zweit)
    pair = GfLicensePair.create!(
      player_id: player.id, season_id:, female:, created_by: @user_id,
      erst_license_id: erst['id'].to_s, erst_team_id: erst_team&.id, erst_club_ids: erst_team&.all_club_ids || [],
      zweit_license_id: zweit['id'].to_s, zweit_team_id: zweit_team&.id,
      zweit_club_ids: zweit_team&.all_club_ids || []
    )
    # Bezugspunkt der Korrekturfrist (#1061): die jüngste manuelle Zuordnung im
    # Altbestand, nicht der Lauf des Abgleichs.
    assigned_at = (history(erst) + history(zweit))
                  .select { |h| h['gf_role'].present? && %w[assign auto].include?(h['source']) }
                  .filter_map { |h| time_of(h) }.max
    pair.record_event!('assign', created_by: @user_id, reason: 'legacy',
                                 data: assigned_at ? { 'created_at' => assigned_at.iso8601(6) } : {})
    pair
  end

  # Kandidaten für #1061: Tausch, als eine andere Lizenz desselben
  # Wettbewerbs durch Transfer ungültig war (Korrektur Zweit → Erst).
  def report_sham_swaps(player, swaps, who)
    swaps.each do |h|
      t = time_of(h)
      next unless t

      transferred = Array(player.licenses).any? do |l|
        Array(l['history']).any? do |e|
          e['license_status_id'].to_i == License::TRANSFER && (et = time_of(e)) && et <= t
        end
      end
      next unless transferred

      counts[:schein_tausch] += 1
      say "SCHEIN-TAUSCH?   #{who}: Tausch vom #{t.to_date} nach Transfer (#1061)"
    end
  end

  # --- 3./4. Ausgabe ----------------------------------------------------------

  def role_snapshot(player)
    Array(player.licenses).to_h { |l| [l['id'].to_s, l['gf_role']] }
  end

  def print_role_changes(player, before, who)
    Array(player.licenses).each do |l|
      old = before[l['id'].to_s]
      next if old == l['gf_role']

      source = history(l).max_by { |h| LicenseEffectiveStatus.sort_key(h) }&.dig('source')
      counts[:"rolle_#{source}"] += 1
      say "ROLLE            #{who}: Lizenz #{l['id']} #{old || 'ohne'} -> #{l['gf_role'] || 'ohne'} (#{source})"
    end
    counts[:spieler] += 1 if Array(player.licenses).any? { |l| before[l['id'].to_s] != l['gf_role'] }
  end

  def report_anomalies(player, who)
    competitions(player).each_key do |season_id, female|
      approved = player.gf_league_licenses(season_id, female)
      erst = approved.count { |l| l['gf_role'] == 'erstlizenz' }
      zweit = approved.count { |l| l['gf_role'] == 'zweitlizenz' }
      ohne = approved.count { |l| l['gf_role'].blank? }
      comp = female ? 'Damen' : 'Herren'
      meldung(:zwei_ohne_rolle, "#{who} #{comp}: #{ohne} erteilte Ligalizenzen ohne Rolle") if ohne > 1 && erst.zero?
      meldung(:erst_neben_ohne, "#{who} #{comp}: Erstlizenz neben Ligalizenz ohne Rolle") if erst == 1 && ohne.positive?
      meldung(:mehrere_erst, "#{who} #{comp}: #{erst} Erstlizenzen") if erst > 1
      meldung(:mehrere_zweit, "#{who} #{comp}: #{zweit} Zweitlizenzen") if zweit > 1
    end
    counting = Array(player.licenses).count do |l|
      l.is_a?(Hash) && l['season_id'].to_i == @season_id && !player.gf_copy?(l) &&
        player.gf_base_status(l) == License::APPROVED && player.gf_league_of(l)&.gf_counting_competition?
    end
    meldung(:mehr_als_zwei, "#{who}: #{counting} erteilte GF-Erwachsenenlizenzen") if counting > 2
  end

  def meldung(key, text)
    counts[key] += 1
    say "MELDUNG          #{text}"
  end

  def summary
    say ''
    say "Paare angelegt: #{counts[:paare]}, Tausche übernommen: #{counts[:tausche]}, " \
        "Tausch-Einträge zu assign: #{counts[:swap_korrigiert]}, Schein-Tausch-Kandidaten: #{counts[:schein_tausch]}"
    roles = counts.select { |k, _| k.to_s.start_with?('rolle_') }.map { |k, v| "#{k.to_s.delete_prefix('rolle_')} #{v}" }
    say "Rollenänderungen: #{roles.join(', ').presence || 'keine'}"
    say "Meldungen: zwei ohne Rolle #{counts[:zwei_ohne_rolle]}, Erst neben ohne #{counts[:erst_neben_ohne]}, " \
        "mehrere Erst #{counts[:mehrere_erst]}, mehrere Zweit #{counts[:mehrere_zweit]}, " \
        "mehr als zwei #{counts[:mehr_als_zwei]}, ausgelassen #{counts[:ausgelassen]}"
    say "Geänderte Spielerprofile: #{counts[:spieler]}#{@apply ? '' : ' (Probelauf, zurückgerollt)'}"
  end

  # --- Hilfen -----------------------------------------------------------------

  # Lizenzen im Ligenwettbewerb der Saison je [season_id, female].
  def competitions(player)
    Array(player.licenses).select { |l| l.is_a?(Hash) && l['season_id'].to_i == @season_id }
                          .group_by { |l| player.gf_competition_key(l) }
                          .except(nil)
  end

  def history(license)
    Array(license['gf_role_history']).select { |h| h.is_a?(Hash) }
  end

  def time_of(entry)
    LicenseEffectiveStatus.parse_time(entry['created_at'])
  end

  def last_before(license, time)
    history(license).select { |h| (t = time_of(h)) && t < time }.max_by { |h| LicenseEffectiveStatus.sort_key(h) }
  end

  def say(text)
    @out.puts(text)
  end
end
