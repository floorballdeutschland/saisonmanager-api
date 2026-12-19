# Erst-/Zweitlizenz im Ligenwettbewerb GF-Erwachsene (api#891, § 6 LZO).
#
# Eine Rolle gibt es nur an ERTEILTEN Lizenzen im Ligenwettbewerb GF-Erwachsene
# (LeagueGfCompetition), nie an Kopien aus Vorrunden und nie an der einzigen
# Ligalizenz. Mit der zweiten erteilten Ligalizenz entsteht das feste Paar
# (GfLicensePair), das die letzte manuelle Zuordnung hält.
#
# `reconcile_gf_roles` läuft als before_save bei jeder Änderung der Lizenzen und
# deckt damit alle Wege ab (Löschen, Ablehnen, Zurückziehen, Transfervollzug,
# Widerruf einer Freigabe, Reaktivierung, künftige Wege):
#
#   0. Lizenzen außerhalb des Ligenwettbewerbs und Kopien verlieren ihre Rolle
#      (`not_adult`, `not_league`, `copy`).
#   1. Nicht erteilte Lizenzen verlieren ihre Rolle (`reset` bei „beantragt“,
#      sonst `invalidated`). Eine Sperre ändert nichts (Basis-Status).
#   2. Paar: Endet eine seiner Lizenzen endgültig, wird es aufgelöst.
#   3. Keine Erstlizenz, genau eine erteilte Zweitlizenz, keine Ligalizenz ohne
#      Rolle und kein bestehendes Paar → Erstlizenz (`promoted`, kein Tausch).
#   4. Widersprüche (mehrere Zweitlizenzen ohne Erstlizenz, zwei Erstlizenzen,
#      zwei Ligalizenzen ohne Rolle, Erstlizenz neben einer ohne Rolle) bleiben
#      stehen und werden gemeldet, nur wenn sie mit diesem Speichern entstehen.
#
# Nur laufende und kommende Saison; abgeschlossene Saisons und Lizenzen ohne
# Saison bleiben unverändert. Im Merge-Modus (LicenseMergeMode, #1065) und bei
# `GfRoleReconciliation.skip` läuft nichts.
module PlayerGfRoles
  extend ActiveSupport::Concern

  GF_ROLES = %w[erstlizenz zweitlizenz].freeze
  GF_ROLE_SWAP_LIMIT = 1

  # Basis-Status, mit dem eine Lizenz des Paars endgültig endet, und der Grund
  # der Auflösung.
  TERMINAL_REASONS = {
    License::DENIED => 'license_denied',
    License::DELETED => 'license_deleted',
    License::TRANSFER => 'transfer',
    License::IGNORED => 'license_ignored',
    License::WITHDRAWN => 'license_withdrawn'
  }.freeze

  include PlayerGfLookup

  included do
    before_save :reconcile_gf_roles, if: :reconcile_gf_roles?
    after_commit :deliver_gf_role_notifications
  end

  # --- Schreiben (mutiert nur, speichert nicht) ------------------------------

  def assign_gf_role(license, role, user_id, source)
    return if license['gf_role'].to_s == role.to_s && source != 'swap'

    if role.blank?
      license.delete('gf_role')
    else
      license['gf_role'] = role
    end
    (license['gf_role_history'] ||= []) << {
      'gf_role' => role,
      'source' => source,
      'created_by' => user_id,
      'created_at' => Time.current.iso8601
    }
  end

  # Setzt die Rollen eines Paars an beiden Lizenzen.
  def apply_gf_pair_roles(pair, user_id, source:, partner_source: 'auto')
    erst = license_by_id(pair.erst_license_id)
    zweit = license_by_id(pair.zweit_license_id)
    assign_gf_role(erst, 'erstlizenz', user_id, source) if erst && erst['gf_role'] != 'erstlizenz'
    assign_gf_role(zweit, 'zweitlizenz', user_id, partner_source) if zweit && zweit['gf_role'] != 'zweitlizenz'
  end

  def gf_role_notifications
    @gf_role_notifications ||= []
  end

  private

  def reconcile_gf_roles?
    will_save_change_to_licenses? && !LicenseMergeMode.active? && !GfRoleReconciliation.skip?
  end

  def gf_relevant_season?(license)
    return false if license['season_id'].blank?

    license['season_id'].to_i >= Setting.current_season_id.to_i
  end

  def reconcile_gf_roles
    # Verlaufseinträge, die ein Controller gerade angehängt hat, tragen noch
    # Symbol-Schlüssel (erst das Speichern macht Strings daraus); der Status
    # einer Lizenz läse sich sonst aus dem vorletzten Eintrag.
    self.licenses = Array(licenses).map { |l| l.is_a?(Hash) ? l.deep_stringify_keys : l }
    user_id = User.current_user&.id
    relevant = Array(licenses).select { |l| l.is_a?(Hash) && gf_relevant_season?(l) }

    relevant.each { |l| reconcile_gf_role_scope(l, user_id) }
    reconcile_gf_copies(relevant, user_id)

    keys = relevant.filter_map { |l| gf_competition_key(l) }.uniq
    keys += gf_active_pair_keys
    keys.uniq.each do |season_id, female|
      reconcile_gf_pair(season_id, female, user_id)
      reconcile_gf_promotion(season_id, female, user_id)
      reconcile_gf_anomalies(season_id, female)
    end
    true
  end

  def gf_active_pair_keys
    return [] if new_record?

    GfLicensePair.active.where(player_id: id).where('season_id >= ?', Setting.current_season_id.to_i)
                 .pluck(:season_id, :female)
  end

  # Schritte 0 und 1.
  def reconcile_gf_role_scope(license, user_id)
    return if license['gf_role'].blank?

    reason = if gf_copy?(license)
               'copy'
             elsif (league = gf_league_of(license)).nil?
               nil # verwaiste Lizenz (Team gelöscht): überspringen
             elsif !league.gf_adult_competition?
               'not_adult'
             elsif !league.gf_league_competition?
               'not_league'
             elsif gf_exception?(license)
               'exception'
             else
               case gf_base_status(license)
               when License::APPROVED then nil
               when License::REQUESTED then 'reset'
               else 'invalidated'
               end
             end
    assign_gf_role(license, nil, user_id, reason) if reason
  end

  # Kopien folgen dem Status ihrer Quelle (Abschnitt 7): Wird die Quelle
  # endgültig ungültig, wird die Kopie es auch.
  def reconcile_gf_copies(relevant, user_id)
    relevant.each do |copy|
      next unless gf_copy?(copy)

      source = license_by_id(copy[License::COPIED_FROM_KEY])
      next unless source

      source_status = gf_base_status(source)
      copy_status = gf_base_status(copy)
      next unless TERMINAL_REASONS.key?(source_status)
      next unless License::ACTIVE_STATUSES.include?(copy_status)

      (copy['history'] ||= []) << {
        'license_status_id' => source_status,
        'reason' => 'Quelllizenz ungültig (Fortführung)',
        'created_by' => user_id,
        'created_at' => Time.current.iso8601
      }
    end
  end

  # Schritt 2: Paar auflösen, wenn eine seiner Lizenzen endgültig endet.
  def reconcile_gf_pair(season_id, female, user_id)
    pair = gf_active_pair(season_id, female)
    return unless pair

    reason = pair.license_ids.filter_map do |lid|
      lic = license_by_id(lid)
      next 'license_removed' unless lic

      league = gf_league_of(lic)
      next 'not_adult' if league && !league.gf_adult_competition?
      next 'not_league' if league && !league.gf_league_competition?

      TERMINAL_REASONS[gf_base_status(lic)]
    end.first
    pair.dissolve!(reason, by: user_id) if reason
  end

  # Schritt 3: Zweitlizenz ohne Erstlizenz wird Erstlizenz (§ 6.1 LZO).
  def reconcile_gf_promotion(season_id, female, user_id)
    approved = gf_league_licenses(season_id, female)
    erst = approved.select { |l| l['gf_role'] == 'erstlizenz' }
    zweit = approved.select { |l| l['gf_role'] == 'zweitlizenz' }
    ohne = approved.select { |l| l['gf_role'].blank? }
    return unless erst.empty? && zweit.size == 1 && ohne.empty?
    # Solange das Paar besteht (die andere Lizenz ist nur zurückgesetzt), keine
    # Umwandlung: sonst kurzfristig Mail und geänderte Pokalberechtigung.
    return if gf_active_pair(season_id, female)

    license = zweit.first
    assign_gf_role(license, 'erstlizenz', user_id, 'promoted')
    gf_role_notifications << { kind: :promoted, license_id: self.class.license_entry_id(license),
                               team_id: license['team_id'].to_i, season_id:, female: }
  end

  # Schritt 4: Widersprüche melden, nur wenn sie mit diesem Speichern entstehen.
  def reconcile_gf_anomalies(season_id, female)
    now = gf_anomaly(gf_league_licenses(season_id, female))
    return if now.nil?

    before = gf_anomaly_before(season_id, female)
    return if before == now

    gf_role_notifications << { kind: :anomaly, anomaly: now, season_id:, female: }
  end

  def gf_anomaly(approved)
    erst = approved.count { |l| l['gf_role'] == 'erstlizenz' }
    zweit = approved.count { |l| l['gf_role'] == 'zweitlizenz' }
    ohne = approved.count { |l| l['gf_role'].blank? }
    return 'two_erst' if erst > 1
    return 'zweit_without_erst' if erst.zero? && zweit > 1
    return 'zweit_beside_unassigned' if erst.zero? && zweit >= 1 && ohne >= 1
    return 'erst_beside_unassigned' if erst >= 1 && ohne >= 1
    return 'two_unassigned' if ohne > 1 && erst.zero? && zweit.zero?

    nil
  end

  # Derselbe Befund auf dem gespeicherten Stand.
  def gf_anomaly_before(season_id, female)
    stored = Array(licenses_in_database).select { |l| l.is_a?(Hash) }
    approved = stored.select do |l|
      !gf_copy?(l) && !gf_exception?(l) && gf_competition_key(l) == [season_id.to_i, female] &&
        gf_base_status(l) == License::APPROVED
    end
    gf_anomaly(approved)
  end

  def deliver_gf_role_notifications
    pending = @gf_role_notifications
    @gf_role_notifications = []
    return if pending.blank?

    GfRoleNotifier.deliver(self, pending)
  end
end
