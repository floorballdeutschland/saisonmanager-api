# Festes Paar aus Erst- und Zweitlizenz je Saison und Wettbewerb (api#891
# Abschnitt 3, § 6.5 / § 6.5.a LZO).
#
# Je Person, Saison und Wettbewerb (`female`) gibt es höchstens ein aktives Paar.
# Es entsteht bei der Erstzuordnung (zweite Ligalizenz wird erteilt) und hält die
# letzte manuelle Zuordnung: `erst_license_id` ist die Erstlizenz.
#
#   - Tausch: Die Rollen werden innerhalb des Paars vertauscht (Ereignis `swap`).
#     Gezählt wird über alle Paare der Saison im Wettbewerb, auch über aufgelöste
#     und über ungültige Lizenzen; der Zähler lässt sich nicht zurücksetzen.
#   - Zurücksetzen einer Lizenz auf „beantragt“ löst das Paar nicht auf. Bei der
#     erneuten Erteilung stellt der SM die Rollen des Paars wieder her.
#   - Endet eine Lizenz endgültig (gelöscht, abgelehnt, zurückgezogen, ungültig
#     wg. Transfer), wird das Paar mit Grund aufgelöst.
#
# Schlüssel einer Lizenz ist (player_id, Lizenz-ID), siehe PlayerLicenseIds.
class GfLicensePair < ApplicationRecord
  ROLES = %w[erstlizenz zweitlizenz].freeze

  # Ein Paar, das so endet, zählt nicht als Kombination der Saison.
  UNCOUNTED_DISSOLVE_REASONS = %w[not_league not_adult unmerge].freeze

  has_many :events, -> { order(:created_at, :id) }, class_name: 'GfLicensePairEvent', dependent: :destroy

  scope :active, -> { where(dissolved_at: nil) }
  scope :for_competition, lambda { |player_id, season_id, female|
    where(player_id:, season_id: season_id.to_i, female: female ? true : false)
  }

  def self.active_for(player_id, season_id, female)
    active.for_competition(player_id, season_id, female).first
  end

  # Ereignisse aller Kombinationen der Saison im Wettbewerb.
  def self.competition_events(player_id, season_id, female)
    GfLicensePairEvent.joins(:gf_license_pair).merge(for_competition(player_id, season_id, female))
  end

  # Tausche aller Kombinationen der Saison im Wettbewerb (§ 6.5.a). Als
  # Korrektur gekennzeichnete Tausche zählen nicht (#1061).
  def self.swap_count(player_id, season_id, female)
    competition_events(player_id, season_id, female).merge(GfLicensePairEvent.counted_swaps).count
  end

  # Wer von `player_ids` in dieser Saison und diesem Wettbewerb schon getauscht
  # hat, mit einer Abfrage für die Liste im Team-Lizenzwesen.
  def self.swapped_player_ids(player_ids, season_id, female)
    for_competition(player_ids, season_id, female).joins(:events).merge(GfLicensePairEvent.counted_swaps)
                                                  .distinct.pluck(:player_id).to_set
  end

  # Korrekturen der Saison im Wettbewerb (#1061, höchstens eine durch die SBK).
  # Die nachträgliche Kennzeichnung durch den Admin zählt nicht.
  def self.corrections(player_id, season_id, female)
    competition_events(player_id, season_id, female).where(kind: 'correction')
  end

  # Gab es in dieser Saison und diesem Wettbewerb schon eine Kombination, die
  # zählt? Eine neue Kombination ist dann nur nach nationalem Transfer
  # (dieselbe Kombination) oder durch Admin möglich (§ 6.5).
  def self.counted_for(player_id, season_id, female)
    for_competition(player_id, season_id, female).where(not_counted: false)
  end

  # Am Saisonwechsel: alle aktiven Paare älterer Saisons mit Grund `season_end`
  # auflösen (keine Umwandlung, Rollen an den Lizenzen bleiben als Verlauf).
  def self.dissolve_season_end!(before_season_id:, by: nil)
    active.where('season_id < ?', before_season_id.to_i).find_each { |p| p.dissolve!('season_end', by:) }
  end

  # Rückwärtswechsel (Korrektur eines versehentlichen Wechsels): Paare, die der
  # Wechsel nach vorn aufgelöst hat, gelten wieder, sofern im Wettbewerb kein
  # neues entstanden ist (Review 23.12.2026).
  def self.restore_season_end!(season_id:, by: nil)
    where(dissolved_reason: 'season_end').where('season_id >= ?', season_id.to_i).find_each do |pair|
      next if active.exists?(player_id: pair.player_id, season_id: pair.season_id, female: pair.female)

      pair.update!(dissolved_at: nil, dissolved_reason: nil, dissolved_by: nil)
      pair.record_event!('restore', created_by: by, reason: 'season_switch_reverted')
    end
  end

  def license_ids
    [erst_license_id, zweit_license_id]
  end

  def includes_license?(license_id)
    license_ids.include?(license_id.to_s)
  end

  def partner_license_id(license_id)
    license_id.to_s == erst_license_id ? zweit_license_id : erst_license_id
  end

  # Rolle einer Lizenz nach der letzten manuellen Zuordnung.
  def role_for(license_id)
    return 'erstlizenz' if license_id.to_s == erst_license_id
    return 'zweitlizenz' if license_id.to_s == zweit_license_id

    nil
  end

  def active?
    dissolved_at.nil?
  end

  def record_event!(kind, created_by: nil, game_operation_id: nil, reason: nil, data: {})
    events.create!(kind:, erst_license_id:, zweit_license_id:, entry_id: SecureRandom.uuid,
                   created_by:, game_operation_id:, reason:, data:, created_at: Time.current)
  end

  # Rollen vertauschen (Tausch), mit Ereignis.
  def swap!(created_by:, game_operation_id: nil, data: {})
    flip_roles!
    record_event!('swap', created_by:, game_operation_id:, data:)
  end

  def flip_roles!
    self.erst_license_id, self.zweit_license_id = zweit_license_id, erst_license_id
    self.erst_team_id, self.zweit_team_id = zweit_team_id, erst_team_id
    self.erst_club_ids, self.zweit_club_ids = zweit_club_ids, erst_club_ids
    save!
  end

  # Korrektur einer Fehleingabe (#1061): Rollen vertauschen wie beim Tausch,
  # Ereignis `correction` mit Begründung, zählt nicht als Tausch.
  # Ein offener Tauschantrag hätte danach das Gegenteil zum Ziel und endet.
  def correct!(created_by:, reason:, game_operation_id: nil)
    flip_roles!
    event = record_event!('correction', created_by:, game_operation_id:, reason:)
    close_open_swaps!(created_by, 'Die Zuordnung wurde korrigiert; der Tausch entfällt.')
    event
  end

  # Jüngste manuelle Zuordnung (Erstzuordnung, Tausch oder Korrektur): Bezugspunkt
  # der Korrekturfrist (#1061).
  def latest_manual_event
    events.where(kind: GfLicensePairEvent::MANUAL_KINDS).max_by { |e| [e.effective_at, e.id] }
  end

  def dissolve!(reason, by: nil)
    return unless active?

    update!(dissolved_at: Time.current, dissolved_reason: reason, dissolved_by: by,
            not_counted: UNCOUNTED_DISSOLVE_REASONS.include?(reason.to_s) || not_counted)
    event = record_event!('dissolve', created_by: by, reason:)
    close_open_swaps!(by, 'Die Kombination besteht nicht mehr.')
    event
  end

  # Ein offener Tauschantrag endet mit dem Paar (Ablehnung, Transfer, Lösen
  # durch den Admin …), sonst sperrte er jeden neuen (Review 23.12.2026). Der
  # Verein bekommt die Abschluss-Mail nach dem Commit.
  def close_open_swaps!(by, reason)
    GfLicenseRequest.swaps.open.where(gf_license_pair_id: id).find_each do |request|
      request.close!('rejected', by:, reason:)
      GfLicenseRequestNotifier.after_commit { GfLicenseRequestNotifier.closed(request.reload) }
    end
  end
end
