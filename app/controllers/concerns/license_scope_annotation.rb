# frozen_string_literal: true

# Verbands-Scope je Lizenz fuer die Anzeige im Spielerprofil.
#
# Drei Knoepfe haengen an einem flachen Recht (`player_set_gf_role`,
# `player_delete_license`, `player_reset_license`), waehrend die Endpunkte
# dahinter zusaetzlich auf den Spielbetrieb der Liga scopen. Ohne diese Stelle verspraeche die Maske etwas,
# das der Schreibweg mit 403 abweist: Eine Landes-SBK saehe den roten
# Loeschknopf auch an der Bundesliga-Lizenz eines ihrer Heimatspieler.
#
# Ausgelagert aus PlayersController, weil die Klasse an ihrer
# Metrics/ClassLength-Grenze liegt (Max 1000, .rubocop_todo.yml).
module LicenseScopeAnnotation
  extend ActiveSupport::Concern

  private

  # Der Spielbetrieb kommt aus dem bereits aufgeloesten Liga-Hash und nicht ueber
  # sbk_can_access_license?: Das Ergebnis ist dasselbe (Team -> Liga ->
  # game_operation_id), aber ohne eine weitere Team-Abfrage je Lizenz und ohne
  # die Datenfehler-Meldung jener Methode. Ein Profil mit vierzig Altlizenzen
  # loeste sonst fuer jedes geloeschte Team eine Sentry-Meldung aus, obwohl hier
  # nichts entschieden, sondern nur angezeigt wird.
  #
  # Ohne aufloesbare Liga bleibt es bei false: Wer nicht weiss, welcher Verband
  # zustaendig ist, ordnet nichts zu und loescht nichts. Fuer VM und TM sind
  # beide Werte immer false, denn beides ist Verbandssache.
  def annotate_license_scopes!(hash)
    ph = current_user.permission_hash
    admin = ph[:admin].present?
    sbk_global = ph[:sbk].present? && ph[:sbk].include?(0)

    Array(hash[:licenses]).each do |lic|
      next unless lic.is_a?(Hash)

      go_id = lic[:league].is_a?(Hash) ? lic[:league][:game_operation_id] : nil
      # `go_id.present?` steht bewusst VOR den Rollen und nicht nur im
      # SBK-Zweig: Sonst kuerzen `admin` und `sbk_global` ab, und eine Lizenz
      # ohne aufloesbare Liga (geloeschtes Team, Team ohne league_id) waere fuer
      # sie als zuordenbar gemeldet. Genau die weist der Schreibweg danach mit
      # 422 ab.
      im_scope = go_id.present? && (admin || sbk_global || ph[:sbk].to_a.include?(go_id))
      lic[:gf_role_editable] = im_scope
      # Nur einschraenken, nie ausweiten: Was die Saison- und Statusregel in
      # Player#full_hash bereits ablehnt, bleibt abgelehnt.
      lic[:delete_allowed] &&= im_scope
      lic[:reset_allowed] &&= im_scope
    end
  end

  # Lizenz in einer kostenfreien Liga (#1005, League#license_fee_exempt): Das
  # Profil zeigt „kostenfrei“ (Fund 21). Wie in der Abrechnung zählt nur die
  # Liga der Mannschaft selbst, nicht eine Pokalliga über cup_leagues.
  def annotate_licenses_free!(hash)
    licenses = Array(hash[:licenses]).select { |lic| lic.is_a?(Hash) }
    league_ids = licenses.filter_map { |lic| lic[:league].is_a?(Hash) ? lic[:league][:id] : nil }.uniq
    exempt = League.where(id: league_ids, license_fee_exempt: true).pluck(:id).to_set
    licenses.each do |lic|
      lic[:licenses_free] = lic[:league].is_a?(Hash) && exempt.include?(lic[:league][:id])
    end
  end

  # Erst-/Zweitlizenz je Lizenz (api#891): Pflicht und Erlaubnis beim Erteilen,
  # Rolle aus der Kombination, Tauschzähler, Tauschfrist, Zuständigkeit, ob
  # dieses Konto tauschen darf. Die API entscheidet, das Frontend zeigt an.
  def annotate_gf_flags!(hash, player)
    gf = GfRoleAssignment.new(player, user: current_user, ph: current_user.permission_hash)
    Array(hash[:licenses]).each do |lic|
      next unless lic.is_a?(Hash)

      license = player.license_by_id(lic[:id] || lic['id'])
      next unless license

      lic[:gf] = gf.flags(license)
      # Für Lizenzen einer Kombination entscheidet die Zuständigkeit (Abschnitt
      # 8), nicht der Spielbetrieb der einzelnen Lizenz.
      lic[:gf_role_editable] = lic[:gf][:gf_authority_permitted] unless lic[:gf][:gf_authority_permitted].nil?
    end
  end

  # Ausnahme der FD-Administration (dritte GF-Lizenz, § 6.3.c): das Datum für
  # alle, die Begründung nur für die eigene Vereinsseite (VM/TM der Mannschaft,
  # Admin). Die Vereins-Lizenzliste sehen alle Vereine der Liga, deshalb hat api#906 dort alle
  # Begründungen entfernt.
  def user_license_gf_exception(license, own_side)
    exception = license['gf_exception']
    return nil unless exception.is_a?(Hash)

    own_side ? { reason: exception['reason'], created_at: exception['created_at'] } : { created_at: exception['created_at'] }
  end

  # Spielerprofil (admin_player): Das Profil sehen auch VM/TM anderer Vereine
  # der Person. Die Begründung einer Ausnahme deshalb nur für die eigene
  # Vereinsseite der Lizenz und die zuständige SBK, sonst nur das Datum; wer
  # sie erteilt hat, nur für den Admin (api#906, Review 29.12.2026).
  def redact_gf_exceptions!(hash)
    ph = current_user.permission_hash
    return if ph[:admin].present?

    licenses = Array(hash[:licenses]).select { |lic| lic.is_a?(Hash) && lic['gf_exception'].is_a?(Hash) }
    teams = Team.where(id: licenses.map { |lic| lic['team_id'] }).index_by(&:id)
    licenses.each do |lic|
      own_side = gf_club_side?(ph, teams[lic['team_id'].to_i]) || sbk_can_access_license?(ph, lic)
      lic['gf_exception'] = user_license_gf_exception(lic, own_side)
    end
  end
end
