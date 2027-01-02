# Zweitlizenz-Antrag und Tauschantrag im SM (#1063).
#
# Zweitlizenz-Antrag (`second_license`): entsteht mit dem Lizenzantrag, wenn die
# Person im selben Wettbewerb (GF Herren bzw. GF Damen) schon eine GF-Ligalizenz
# hat, erteilt oder beantragt. Er hält die Rolle der neuen Lizenz
# (`requested_role`) und sammelt die Zustimmungen. Ins Kontingent zählt erst die
# erteilte Kombination. Die SBK erteilt die Lizenz erst, wenn alle Zustimmungen
# vorliegen; die Rolle wird wirksam, sobald beide Lizenzen erteilt sind. Wie
# jeder Lizenzantrag bleibt er bis zur Entscheidung stehen und verfällt nicht.
#
# Tauschantrag (`swap`): VM oder TM eines der beiden Vereine; Zustimmungen wie
# oben, entschieden von den SBKs beider Spielbetriebe. Liegen alle vor, wird
# getauscht.
#
# Der Zweitlizenz-Antrag klärt nur, ob die Lizenz zulässig ist; kostenpflichtig
# ist allein der Lizenzantrag (Festlegung 02.01.2027). Wird der
# Zweitlizenz-Antrag abgelehnt, bleibt die Lizenz deshalb `beantragt` und
# gesperrt (#awaiting_correction?): Der Verein stellt einen korrigierten Antrag
# (GfSecondLicenseCorrection) oder zieht die Lizenz zurück.
#
# Status: offen sind `pending_consents` (es fehlen Zustimmungen) und `ready`
# (alle da, die Lizenz wartet auf die SBK). Danach `approved` (Lizenz erteilt
# bzw. getauscht), `rejected`, `withdrawn` oder `converted` (die
# bestehende Lizenz endete, der Antrag ist ein normaler Lizenzantrag).
class GfLicenseRequest < ApplicationRecord
  KINDS = %w[second_license swap].freeze
  OPEN_STATUSES = %w[pending_consents ready].freeze
  STATUSES = (OPEN_STATUSES + %w[approved rejected withdrawn converted]).freeze
  STATUS_LABELS = {
    'pending_consents' => 'Zustimmungen ausstehend', 'ready' => 'bereit zur Entscheidung',
    'approved' => 'erteilt', 'rejected' => 'abgelehnt',
    'withdrawn' => 'zurückgezogen', 'converted' => 'normaler Lizenzantrag'
  }.freeze
  # Markierung an der Lizenz, solange der Zweitlizenz-Antrag offen oder nach
  # einer Ablehnung nicht ersetzt ist: nicht spielberechtigt, auch wenn der
  # Verband beantragte Lizenzen zulässt.
  LICENSE_KEY = 'gf_request_id'.freeze

  belongs_to :player
  belongs_to :gf_license_pair, optional: true
  has_many :consents, class_name: 'GfLicenseConsent', dependent: :destroy

  validates :kind, inclusion: { in: KINDS }
  validates :status, inclusion: { in: STATUSES }
  validates :requested_role, inclusion: { in: PlayerGfRoles::GF_ROLES }, if: :second_license?

  scope :open, -> { where(status: OPEN_STATUSES) }
  scope :second_licenses, -> { where(kind: 'second_license') }
  scope :swaps, -> { where(kind: 'swap') }

  # Alle beteiligten Vereine: antragstellende und bestehende Mannschaft (mit
  # SG-Partnern) sowie die Vereine der Zustimmungen (GfClubAddresses).
  def involved_club_ids
    teams = Team.where(id: [team_id, existing_team_id].compact)
    ([requesting_club_id] + teams.flat_map(&:all_club_ids) + consents.map(&:club_id)).compact.uniq
  end

  def self.enabled?
    Setting.current&.gf_license_requests_enabled ? true : false
  end

  # Grund am Antrag beim Saisonwechsel (Fund 32, Staging-Test 28.12.2026); an
  # der Lizenz steht er mit dem Präfix „Zweitlizenz-Antrag: “.
  SEASON_END_REASON = 'Der Antrag wurde bis zum Saisonwechsel nicht abgeschlossen.'.freeze

  # Anträge älterer Saisons als `to_season_id`, die der Saisonwechsel nach vorn
  # beendet: offene und abgelehnte, die noch auf eine Korrektur warten.
  def self.closing_before(to_season_id)
    open.or(second_licenses.where(status: 'rejected')).includes(:player)
        .select { |r| ReleaseSeasonSwitch.forward?(r.season_id, to_season_id) && (r.open? || r.awaiting_correction?) }
  end

  # Beim Saisonwechsel nach vorn enden diese Anträge (Festlegung 23.12.2026):
  # abgelehnt, hier samt der neuen Lizenz eines Zweitlizenz-Antrags, denn
  # korrigieren lässt sich nichts mehr. Gibt die geschlossenen Anträge zurück;
  # die Mails verschickt der Aufrufer nach dem Commit.
  def self.close_season_end!(to_season_id, user:)
    closing_before(to_season_id).each do |request|
      # Frisch: Eine Person kann an mehreren Anträgen hängen.
      flow = GfLicenseRequestFlow.new(Player.find(request.player_id), user:, ph: {})
      if request.open?
        flow.refuse!(request, SEASON_END_REASON, end_license: true)
      else
        flow.end_refused!(request, SEASON_END_REASON)
      end
    end
  end

  # Muss der Verein oder die SBK noch etwas tun? Für den Menüpunkt bei
  # ausgeschaltetem Ablauf: offene Anträge und abgelehnte ab der laufenden
  # Saison, deren Lizenz noch beantragt ist.
  def self.pending_any?
    open.exists? || awaiting_correction_now.any?
  end

  def self.awaiting_correction_now
    second_licenses.where(status: 'rejected', season_id: Setting.current_season_id.to_i..)
                   .includes(:player).select(&:awaiting_correction?)
  end

  # Offener oder erteilter Zweitlizenz-Antrag, an dem die Lizenz beteiligt ist.
  def self.for_license(player_id, license_id)
    second_licenses.where(player_id:, status: OPEN_STATUSES + ['approved'])
                   .where('license_id = :id OR existing_license_id = :id', id: license_id.to_s)
                   .order(created_at: :desc).first
  end

  # Abgelehnter Zweitlizenz-Antrag, der die Lizenz `license` der Person noch
  # sperrt (Markierung an der Lizenz), oder nil.
  def self.refused_for(player_id, license)
    marker = license.is_a?(Hash) && license[LICENSE_KEY].presence
    return nil unless marker && player_id

    second_licenses.find_by(id: marker, player_id:, status: 'rejected')
  end

  # Abgelehnt, der Lizenzantrag steht aber noch: Der Verein kann korrigieren
  # oder die Lizenz zurückziehen.
  def awaiting_correction?
    return false unless second_license? && status == 'rejected'

    license = player&.license_by_id(license_id)
    license.present? && license[LICENSE_KEY].to_s == id.to_s && player.gf_base_status(license) == License::REQUESTED
  end

  # Die SBK weiß schon von der Expresslizenz, auch aus einem ersetzten Antrag:
  # Der Zuschlag entfällt dann beim Ende der Lizenz nicht mehr.
  def express_announced?
    data['express_notified'].present? || data['express_notified_before'].present?
  end

  # Antragsnummer für Formular, Liste und Mails: „ZLA-0042“ (Zweitlizenz-
  # Anträge). Eine Zählung für beide Arten und alle Saisons, die Zahl ist die
  # ID. Vier Stellen sind die Mindestlänge, nach 9999 folgt ZLA-10000.
  def number
    "ZLA-#{id.to_s.rjust(4, '0')}"
  end

  def second_license?
    kind == 'second_license'
  end

  def swap?
    kind == 'swap'
  end

  def open?
    OPEN_STATUSES.include?(status)
  end

  # Rolle einer der beiden Lizenzen nach dem Antrag.
  def role_for(lid)
    return nil unless second_license?
    return requested_role if lid.to_s == license_id.to_s

    requested_role == 'erstlizenz' ? 'zweitlizenz' : 'erstlizenz'
  end

  def pending_consents
    consents.select { |c| c.status == 'pending' }
  end

  # Zustimmungen der Person und der Vereine; die der SBKs kommen danach.
  def club_consents_complete?
    consents.reject { |c| c.party == 'game_operation' }.all? { |c| c.status == 'given' }
  end

  def consents_complete?
    consents.all? { |c| c.status == 'given' }
  end

  # Nach jeder Zustimmung: offen → bereit, wenn nichts mehr fehlt.
  def refresh_status!
    return unless open?

    # Frisch lesen: Die Zustimmung wurde über ein anderes Objekt entschieden.
    consents.reset
    update!(status: consents_complete? ? 'ready' : 'pending_consents')
  end

  def close!(status, by: nil, reason: nil)
    update!(status:, decided_at: Time.current, decided_by: by, decision_reason: reason)
    void_links!
  end

  # Links an die Person gelten nach dem Ende des Antrags nicht mehr.
  def void_links!
    consents.where.not(token_digest: nil).update_all(token_digest: nil)
  end

  # Gemerkt: as_summary_json und die Mails fragen mehrfach (Review 29.12.2026).
  def team
    return @team if defined?(@team) && @team_for == team_id

    @team_for = team_id
    @team = Team.find_by(id: team_id)
  end

  def existing_team
    return @existing_team if defined?(@existing_team) && @existing_team_for == existing_team_id

    @existing_team_for = existing_team_id
    @existing_team = Team.find_by(id: existing_team_id)
  end

  def missing_text
    pending_consents.map(&:neutral_label).uniq.join(', ')
  end

  # Wer entschieden hat, als Stelle (Fund 35, Nachtest 30.12.2026):
  # „FD-Administration“, „SBK <Spielbetrieb>“ oder der Verein (der ablehnende,
  # beim Rückzug der antragstellende). nil ohne Person, etwa beim Abschluss zum Saisonwechsel. Den Namen
  # der Person sehen nur SBK und Admin (decided_by_name).
  def decided_by_label
    user = decider
    return nil unless user

    perms = user.permission_hash
    return 'FD-Administration' if perms[:admin].present?

    sbk_ids = Array(perms[:sbk]).flatten.map(&:to_i)
    return Club.find_by(id: deciding_club_id(user))&.name if sbk_ids.empty?

    go = decider_game_operation(sbk_ids)
    go ? "SBK #{go.short_name.presence || go.name}" : 'SBK'
  end

  def decided_by_name
    user = decider
    user && [user.first_name, user.last_name].compact_blank.join(' ').presence
  end

  def as_summary_json
    {
      id:, number:, kind:, status:, status_label: STATUS_LABELS[status], open: open?,
      awaiting_correction: awaiting_correction?, player_id:, season_id: season_id.to_s,
      female:,
      player_name: [player&.first_name, player&.last_name].compact.join(' '),
      # league_id: Liga der neuen Lizenz, für den Weg in die Lizenzverwaltung (Fund 15).
      license_id:, team_id:, team_name: team&.name, league_id: team&.league_id, league_name: team&.league&.name,
      existing_license_id:, existing_team_id:, existing_team_name: existing_team&.name,
      existing_league_name: existing_team&.league&.name,
      requested_role:, requesting_club_id:, created_at: created_at&.iso8601,
      decided_at: decided_at&.iso8601, decision_reason:, decided_by_label:,
      consents: neutral_consents.map(&:as_summary_json)
    }
  end

  # Zustimmungen für alle, die die Angabe zum Sorgerecht nicht sehen: Person
  # bzw. Sorgeberechtigte als ein Eintrag. Zwei Einträge gibt es nur bei
  # getrennt Lebenden, schon die Anzahl verriete das (#1087). Gezeigt wird der
  # maßgebliche Stand: abgelehnt vor ausstehend vor zugestimmt.
  def neutral_consents
    persons, others = consents.sort_by(&:id).partition(&:person?)
    [persons.min_by { |c| [%w[refused pending given].index(c.status), c.id] }, *others].compact
  end

  private

  def decider
    return @decider if defined?(@decider) && @decider_for == decided_by

    @decider_for = decided_by
    @decider = decided_by && User.find_by(id: decided_by)
  end

  # Der Verein, der seine Zustimmung verweigert hat, sonst der antragstellende
  # (Rückzug, Formular der Person).
  def deciding_club_id(user)
    refused = consents.find { |c| c.status == 'refused' && c.club_id && c.decided_by == user.id }
    refused&.club_id || requesting_club_id
  end

  # Spielbetrieb, für den die SBK entschieden hat: der der neuen Lizenz, sonst
  # der der bestehenden, sonst ihr erster. [0] heißt: alle Spielbetriebe.
  def decider_game_operation(sbk_ids)
    candidates = [team&.main_round_league&.game_operation_id, existing_team&.league&.game_operation_id].compact
    go_id = candidates.find { |id| sbk_ids.include?(0) || sbk_ids.include?(id) } || (sbk_ids - [0]).first
    go_id && GameOperation.find_by(id: go_id)
  end
end
