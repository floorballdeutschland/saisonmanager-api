# frozen_string_literal: true

# Zentraler Abgleich der Erst-/Zweitlizenz-Zuordnung (gf_role) nach § 6 LZO
# (#891).
#
# Bis hierher wurde die Zuordnung nur gegengebucht, wenn sie aktiv gesetzt
# wurde. Bei keinem Statuswechsel wurde eine Partnerlizenz umgewandelt: Nach
# einem Transfer, einem Löschen, einer Ablehnung oder dem Widerruf einer
# Freigabe blieb eine Zweitlizenz ohne gültige Erstlizenz stehen, und die
# Rolle hing weiter an der ungültigen Lizenz.
#
# Der Abgleich läuft deshalb als before_save, sobald sich die Lizenzen ändern.
# Damit deckt er jeden Weg ab, auch künftige. Regeln:
#
# 0. Eine Rolle gibt es nur im Ligenwettbewerb GF-Erwachsene
#    (League#gf_league_competition?). Jugend verliert sie mit `not_adult`,
#    Pokal, DM und Trophy mit `not_league`.
# 1. Eine Rolle gibt es nur an erteilten Lizenzen (Basis-Status, eine Sperre
#    ändert nichts). Zurückgesetzt auf „beantragt" → `reset`, gelöscht →
#    `license_deleted`, sonst (Transfer, Ablehnung, Rückzug) → `invalidated`.
# 2. Keine erteilte Erstlizenz, genau eine erteilte Zweitlizenz und keine
#    erteilte Lizenz ohne Zuordnung → die Zweitlizenz wird Erstlizenz
#    (`promoted`, kein Tausch nach § 6.5.a).
# 3. Mehrere Zweitlizenzen ohne Erstlizenz, eine Zweitlizenz neben einer
#    Lizenz ohne Zuordnung oder mehrere Erstlizenzen → keine Änderung, Meldung
#    an die Lizenzstelle. Welche Lizenz Erstlizenz ist, entscheidet die SBK.
#
# Abgeglichen werden nur Lizenzen der laufenden und künftiger Saisons. Ältere
# Saisons sind abgeschlossen: Ein Speichern des Profils soll dort weder Rollen
# umschreiben noch Mails an Vereine auslösen.
#
# Der Verlauf bleibt in gf_role_history. Mails gehen erst nach dem Commit.
module PlayerGfRoles
  extend ActiveSupport::Concern

  GF_ROLE_ANOMALIES = %w[mehrere_erstlizenzen mehrere_zweitlizenzen zweitlizenz_neben_lizenz_ohne_zuordnung].freeze

  included do
    before_save :reconcile_gf_roles, if: :licenses_changed?
    after_commit :deliver_gf_role_notifications
    after_rollback :discard_gf_role_notifications
  end

  # Gleicht die Rollen ab (mutiert nur, speichert nicht) und merkt sich, was
  # nach dem Commit gemeldet werden muss. Liefert die Änderungen als Liste von
  # [license_id, source].
  def reconcile_gf_roles
    # Vor dem Speichern können Einträge noch Symbol-Schlüssel tragen
    # (PlayersController#license_request_entry schreibt `license_status_id:`);
    # erst die JSON-Serialisierung macht daraus Strings. Ohne diese
    # Vereinheitlichung hielte der Abgleich eine eben erteilte Lizenz noch für
    # beantragt und nähme ihr die Rolle.
    list = (licenses || []).map { |l| l.is_a?(Hash) ? l.deep_stringify_keys : l }
    # Ohne eine einzige Rolle gibt es nichts umzuwandeln und nichts zu melden.
    return [] if list.none? { |l| l.is_a?(Hash) && l['gf_role'].present? }

    self.licenses = list

    old_list = new_record? ? [] : Array(attribute_in_database(:licenses))
    leagues = gf_leagues_by_team_id(list + old_list)
    user_id = gf_role_actor_id
    changes = []

    list.each do |license|
      next unless gf_role_reconcilable?(license) && license['gf_role'].present?

      source = gf_role_removal_source(license, leagues[license['team_id'].to_i])
      next unless source

      assign_gf_role(license, nil, user_id, source)
      changes << [license['id'], source]
    end

    gf_competitions(list, leagues).each_value do |group|
      erst, zweit, none = gf_role_partition(group)
      next unless erst.empty? && zweit.size == 1 && none.empty?

      assign_gf_role(zweit.first, 'erstlizenz', user_id, 'promoted')
      changes << [zweit.first['id'], 'promoted']
      gf_role_notifications << [:promoted, zweit.first['id']]
    end

    # Nur melden, was mit diesem Speichern neu entsteht. Sonst ginge bei jedem
    # weiteren Speichern des Profils dieselbe Mail an die Lizenzstelle.
    known = gf_role_anomalies(old_list, leagues)
    gf_role_anomalies(list, leagues).each do |anomaly|
      gf_role_notifications << [:anomaly, anomaly] unless known.include?(anomaly)
    end

    changes
  end

  # Auffälligkeiten nach Regel 3 als [season_id, female, art].
  def gf_role_anomalies(list, leagues = gf_leagues_by_team_id(list))
    gf_competitions(list, leagues).filter_map do |(season_id, female), group|
      erst, zweit, none = gf_role_partition(group)
      kind = if erst.size > 1
               'mehrere_erstlizenzen'
             elsif erst.empty? && zweit.size > 1
               'mehrere_zweitlizenzen'
             elsif erst.empty? && zweit.any? && none.any?
               'zweitlizenz_neben_lizenz_ohne_zuordnung'
             end
      [season_id, female, kind] if kind
    end
  end

  private

  def gf_role_notifications
    @gf_role_notifications ||= []
  end

  # Erteilte Lizenzen im Ligenwettbewerb, je Wettbewerb (Saison, Herren/Damen).
  def gf_competitions(list, leagues)
    list.each_with_object({}) do |license, groups|
      next unless gf_role_reconcilable?(license)

      league = leagues[license['team_id'].to_i]
      next unless league&.gf_league_competition?
      next unless LicenseEffectiveStatus.base_status_id(license) == License::APPROVED

      (groups[[license['season_id'].to_s, league.gf_competition_female?]] ||= []) << license
    end
  end

  # season_id ist eine fortlaufende Nummer (als Text gespeichert). Der
  # Vergleich läuft deshalb über to_i in Ruby, nie als Text.
  def gf_role_reconcilable?(license)
    return false unless license.is_a?(Hash)

    @gf_role_current_season ||= Setting.current_season_id.to_i
    license['season_id'].to_i >= @gf_role_current_season
  end

  def gf_role_partition(group)
    [
      group.select { |l| l['gf_role'] == 'erstlizenz' },
      group.select { |l| l['gf_role'] == 'zweitlizenz' },
      group.select { |l| l['gf_role'].blank? }
    ]
  end

  # Ohne auflösbare Liga bleibt die Rolle stehen: Dann lässt sich nicht
  # entscheiden, und eine still entfernte Rolle wäre schlimmer.
  def gf_role_removal_source(license, league)
    return nil unless league
    return 'not_adult' unless league.gf_adult?
    return 'not_league' unless league.gf_league_competition?

    case LicenseEffectiveStatus.base_status_id(license)
    when License::APPROVED then nil
    when License::REQUESTED then 'reset'
    when License::DELETED then 'license_deleted'
    else 'invalidated'
    end
  end

  def gf_leagues_by_team_id(list)
    team_ids = list.filter_map { |l| l['team_id'].presence&.to_i if l.is_a?(Hash) }.uniq
    return {} if team_ids.empty?

    Team.where(id: team_ids).includes(:league).to_h { |team| [team.id, team.league] }
  end

  # Wer gespeichert hat: im Request der angemeldete Benutzer (PaperTrail kennt
  # ihn aus ApplicationController), im Rake-Lauf niemand (= System).
  def gf_role_actor_id
    Integer(PaperTrail.request.whodunnit.to_s, exception: false)
  end

  def deliver_gf_role_notifications
    pending = @gf_role_notifications
    @gf_role_notifications = nil
    Array(pending).each do |kind, payload|
      case kind
      when :promoted then GfRoleMailer.promoted(self, payload).deliver_later
      when :anomaly then GfRoleMailer.anomaly(self, *payload).deliver_later
      end
    end
  end

  def discard_gf_role_notifications
    @gf_role_notifications = nil
  end
end
