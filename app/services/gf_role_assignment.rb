# Manuelle Wege zur Erst-/Zweitlizenz (api#891 Abschnitte 2, 3 und 8):
# Erteilen (`on_approve`), Tausch und Erstzuordnung (`change_role`),
# Rechte bei Statuswechseln (`transition_blocked_reason`) und die Angaben für
# das Frontend (`flags`). Die automatischen Folgen erledigt der Abgleich
# (PlayerGfRoles#reconcile_gf_roles) beim Speichern.
#
# Alle Methoden mutieren den Spieler nur im Speicher; Paar und Ereignisse werden
# sofort geschrieben. Der Aufrufer speichert den Spieler in derselben
# Transaktion (siehe PlayersController).
#
# Fachliche Absagen sind Texte (→ 422), nie Ausnahmen.
class GfRoleAssignment
  ROLES = PlayerGfRoles::GF_ROLES

  attr_reader :player, :user, :ph
  # Eingangsdatum des Tauschformulars (ISO-Datum), Pflicht für die SBK.
  attr_accessor :swap_form_received_on
  # Begründung, mit der der Admin eine weitere Ligalizenz als Ausnahme erteilt.
  attr_accessor :exception_reason

  def initialize(player, user:, ph:, swap_form_received_on: nil, exception_reason: nil)
    @player = player
    @user = user
    @ph = ph || {}
    @swap_form_received_on = swap_form_received_on
    @exception_reason = exception_reason
  end

  def admin?
    ph[:admin].present?
  end

  # --- Erteilen -------------------------------------------------------------

  # Wird nach dem Statuswechsel auf „erteilt“ aufgerufen (Lizenz im Speicher
  # bereits erteilt). Gibt einen Absagetext oder nil zurück.
  def on_approve(license, requested_role)
    requested_role = requested_role.presence
    return 'Ungültige Erst-/Zweitlizenz-Zuordnung.' if requested_role && ROLES.exclude?(requested_role)

    # Vor dem Wettbewerb: Für vergangene Saisons gibt es keinen, die Ablehnung
    # gilt trotzdem.
    refused = refused_request_message(license)
    return refused if refused

    context = competition_context(license)
    if context.nil?
      return requested_role ? 'Eine Erst-/Zweitlizenz gibt es nur im Ligenwettbewerb Großfeld-Erwachsene.' : nil
    end

    season_id, female = context
    others = player.gf_league_licenses(season_id, female) - [license]
    pair = player.gf_active_pair(season_id, female) || adopt_legacy_pair(season_id, female)

    return restore_after_reset(pair, license, requested_role) if pair&.includes_license?(license_id(license))

    if pair || others.size > 1
      return third_license_message unless grant_exception!(license)

      close_request_on_exception(license)
      return nil
    end

    # Zweitlizenz-Antrag im SM (#1063): Die Rolle kommt aus dem Antrag und wird
    # wirksam, sobald beide Lizenzen erteilt sind, egal in welcher Reihenfolge.
    request = second_license_request(license)
    # Bestand aus dem erteilten Antrag schon eine Kombination, ist er erledigt:
    # Nach Tausch oder Korrektur nennt er die alten Rollen und sperrte die
    # erneute Erteilung nach einem Transfer (wie #request_flags).
    request = nil if request && !request.open? && request_paired?(request)
    # Übergeht der Admin beim Antrag die Sperren (`override_reason`), gilt das
    # auch für die Erteilung durch die SBK (Review 23.12.2026).
    override = request&.data.is_a?(Hash) && request.data['override_reason'].present?
    reapproved = false
    if request
      blocked = second_license_request_blocked(request, license, override)
      return blocked if blocked

      requested_role = request.role_for(license_id(license))
      reapproved = !request.open? && request.license_id.to_s == license_id(license).to_s
      close_second_license_request(request, license)
    end

    if others.empty?
      return reapproval_quota_refusal(request, override) if reapproved
      return nil if request

      return requested_role ? 'Die einzige Ligalizenz im Wettbewerb trägt keine Erst-/Zweitlizenz.' : nil
    end

    # Das Kontingent prüft die Erteilung, solange der Ablauf an ist, auch mit
    # Antrag. Wen der Antrag schon zählt (GfQuota#granted_request_entries: neue
    # Lizenz erteilt, bestehende beantragt), überspringt die Prüfung; lebt eine
    # Lizenz nach Transfer oder Ablehnung wieder auf, wird neu geprüft
    # (Review 23.12.2026). Die Prüfung liest den Stand in der Datenbank: Der
    # Spieler wird erst danach gespeichert, die Reihenfolge ist Absicht.
    create_pair(license, others.first, requested_role, season_id, female,
                quota_check: GfLicenseRequest.enabled? && !override, request:)
  end

  # --- Tausch und Erstzuordnung über die Spielermaske ---------------------------

  def change_role(license, role)
    role = role.presence
    return release_pair(license) if role.nil?
    return 'Ungültige Erst-/Zweitlizenz-Zuordnung.' if ROLES.exclude?(role)

    context = competition_context(license)
    return 'Eine Erst-/Zweitlizenz gibt es nur im Ligenwettbewerb Großfeld-Erwachsene.' if context.nil?
    unless player.gf_base_status(license) == License::APPROVED
      return 'Nur erteilte Lizenzen tragen eine Erst-/Zweitlizenz.'
    end

    season_id, female = context
    pair = player.gf_active_pair(season_id, female) || adopt_legacy_pair(season_id, female)
    if pair.nil?
      others = player.gf_league_licenses(season_id, female) - [license]
      return 'Die einzige Ligalizenz im Wettbewerb trägt keine Erst-/Zweitlizenz.' if others.empty?
      return third_license_message if others.size > 1

      return create_pair(license, others.first, role, season_id, female)
    end
    return third_license_message unless pair.includes_license?(license_id(license))
    return 'Die Zuordnung ist unverändert.' if pair.role_for(license_id(license)) == role

    swap(pair, season_id, female)
  end

  # Zuordnung lösen (§ 6.5.a): nur Admin, kein Standardweg. Das Paar wird
  # aufgelöst und zählt weiter als Kombination der Saison; beide Lizenzen
  # verlieren die Rolle.
  def release_pair(license)
    return 'Eine Zuordnung lösen darf nur die FD-Administration.' unless admin?

    context = competition_context(license)
    pair = context && (player.gf_active_pair(*context) || adopt_legacy_pair(*context))
    return 'Zu dieser Lizenz besteht keine Kombination.' unless pair&.includes_license?(license_id(license))

    pair.dissolve!('admin_release', by: user&.id)
    pair.license_ids.each do |lid|
      lic = player.license_by_id(lid)
      player.assign_gf_role(lic, nil, user&.id, 'admin_release') if lic && lic['gf_role'].present?
    end
    nil
  end

  # --- Statuswechsel einer Lizenz in einer Kombination -------------------------

  # Zurücksetzen und Reaktivieren einer Lizenz, die zu einer Kombination gehört,
  # nur durch die zuständige SBK oder Admin; ein Endstatus → erteilt bzw.
  # „gelöscht → beantragt“ nur Admin.
  def transition_blocked_reason(license, target_status_id)
    return nil if admin?

    pair = pair_of(license)
    return nil unless pair

    from = player.gf_base_status(license)
    if PlayerGfRoles::TERMINAL_REASONS.key?(from) &&
       (target_status_id == License::APPROVED || (from == License::DELETED && target_status_id == License::REQUESTED))
      return 'Diese Lizenz gehörte zu einer Kombination aus Erst- und Zweitlizenz. ' \
             'Sie wieder zu erteilen oder zu beantragen ist der FD-Administration vorbehalten.'
    end

    resetting = from == License::APPROVED && target_status_id == License::REQUESTED
    reactivating = from == License::REQUESTED && target_status_id == License::APPROVED
    return nil unless resetting || reactivating
    return nil if pair.active? && authority_permitted?(pair)
    return nil unless pair.active?

    "Diese Lizenz gehört zu einer Kombination aus Erst- und Zweitlizenz. Zuständig ist #{authority_label(pair)}."
  end

  # --- Angaben für das Frontend ------------------------------------------------

  # Je Lizenz: Muss bzw. darf beim Erteilen eine Rolle gewählt werden, wie steht
  # sie in der Kombination, wer ist zuständig, darf getauscht werden?
  # `with_correction: false` für Listen: Korrekturstand und Verlauf (#1061)
  # kosten je Lizenz mehrere Abfragen und braucht dort niemand.
  def flags(license, with_correction: true)
    context = competition_context(license)
    return { gf_league_competition: false, gf_role_required: false, gf_role_allowed: false } if context.nil?

    season_id, female = context
    approved = player.gf_league_licenses(season_id, female)
    others = approved - [license]
    pair = player.gf_active_pair(season_id, female)
    in_pair = pair&.includes_license?(license_id(license))
    approved_self = player.gf_base_status(license) == License::APPROVED
    swaps = player.gf_swap_count(season_id, female)
    authority = pair ? GfRoleAuthority.for_pair(pair) : nil
    swap_blocked = profile_swap_blocked_reason(pair, in_pair, approved_self, season_id, female)

    {
      gf_league_competition: true,
      # Beim Erteilen: Pflicht, wenn sie die zweite Ligalizenz wird und kein Paar
      # die Rolle vorgibt.
      gf_role_required: !approved_self && pair.nil? && others.size == 1,
      gf_role_allowed: (!approved_self && pair.nil? && others.size == 1) || (in_pair ? true : false),
      gf_pair_role: in_pair ? pair.role_for(license_id(license)) : nil,
      gf_pair_id: in_pair ? pair.id : nil,
      gf_swap_count: swaps,
      gf_swap_limit: PlayerGfRoles::GF_ROLE_SWAP_LIMIT,
      gf_swap_end: Setting.deadline_in_season('gf_role_swap_end', season_id)&.iso8601,
      gf_authority: authority&.label,
      gf_authority_game_operation_id: authority&.game_operation_id,
      gf_authority_reason: authority ? GfRoleAuthority::REASONS[authority.reason] : nil,
      # Darf dieses Konto als zuständige SBK handeln (Abschnitt 8)? Ohne Paar
      # entscheidet der Spielbetrieb der Lizenz (gf_role_editable).
      gf_authority_permitted: authority ? GfRoleAuthority.permitted?(ph, authority) : nil,
      gf_may_swap: swap_blocked.nil?,
      # Warum die Tausch-Knöpfe gesperrt sind (Fund 1); nil, wenn getauscht werden darf.
      gf_swap_blocked_reason: swap_blocked,
      # Tausch durch die SBK nur mit Eingangsdatum des Formulars (#1062 Teil B);
      # mit dem Tauschantrag im SM (#1063) entfällt beides.
      gf_swap_form_required: !admin? && !GfLicenseRequest.enabled?,
      gf_requests_enabled: GfLicenseRequest.enabled?
    }.merge(with_correction ? correction_flags(license, (pair if in_pair), season_id, female) : {})
      .merge(request_flags(license, pair))
  end

  # Zweitlizenz-Antrag (#1063): Rolle aus dem Antrag statt Auswahl bei der
  # Erteilung, Stand der Zustimmungen.
  #
  # Ein erteilter Antrag entfällt, sobald ein Paar mit beiden Lizenzen besteht,
  # aktiv oder aufgelöst (Fund 26, Staging-Test 28.12.2026): Nach dem Auflösen
  # stand sonst an beiden Lizenzen „erteilt, beantragt als …“, an der
  # bestehenden mit der Rolle der neuen.
  def request_flags(license, pair)
    refused = pair.nil? && GfLicenseRequest.refused_for(player.id, license)
    return refused_request_flags(refused) if refused && player.gf_refusal_blocks?(license)

    request = pair.nil? && second_license_request(license)
    return {} unless request
    return {} if request.status == 'approved' && request_paired?(request)

    role = request.role_for(license_id(license))
    { gf_role_required: false, gf_role_allowed: false, gf_requested_role: role,
      gf_request: request.as_summary_json
                         .slice(:id, :number, :kind, :status, :status_label, :requested_role, :consents)
                         .merge(may_close: may_close_request?(request, license)),
      # Kostenfrei ablehnen: Admin immer, die SBK nur bei vollem Kontingent und
      # nur die neue Lizenz des Antrags (Review 23.12.2026).
      gf_free_rejection_allowed: if request.license_id.to_s == license_id(license).to_s
                                   GfLicenseRequestFlow.new(player, user:, ph:).free_rejection_allowed?(request)
                                 else
                                   admin?
                                 end }
  end

  # „Nur Zweitlizenz-Antrag ablehnen“ steht an der neuen Lizenz, nicht an der
  # bestehenden.
  def may_close_request?(request, license)
    request.license_id.to_s == license_id(license).to_s &&
      GfLicenseRequestFlow.new(player, user:, ph:).may_close?(request)
  end

  # Abgelehnter Zweitlizenz-Antrag, Lizenz noch beantragt: Die SBK erteilt erst
  # nach einem neuen Antrag, der Admin wählt die Rolle selbst.
  def refused_request_flags(request)
    flags = { gf_requested_role: request.requested_role,
              gf_request: request.as_summary_json.slice(:id, :number, :kind, :status, :status_label, :requested_role,
                                                        :consents, :awaiting_correction),
              gf_free_rejection_allowed: GfLicenseRequestFlow.new(player, user:, ph:).free_rejection_allowed?(request) }
    admin? ? flags : flags.merge(gf_role_required: false, gf_role_allowed: false)
  end

  # Grund, warum im Profil nicht getauscht werden kann, oder nil (Fund 1).
  def profile_swap_blocked_reason(pair, in_pair, approved_self, season_id, female)
    return 'Zu dieser Lizenz besteht keine Kombination aus Erst- und Zweitlizenz.' unless in_pair
    return 'Nur erteilte Lizenzen tragen eine Erst-/Zweitlizenz.' unless approved_self

    swap_blocked_reason(pair, season_id, female, check_form: false)
  end

  def request_paired?(request)
    ids = [request.license_id, request.existing_license_id].compact.map(&:to_s)
    ids.size == 2 && GfLicensePair.exists?(player_id: player.id, erst_license_id: ids, zweit_license_id: ids)
  end

  # Korrektur (#1061): Frist, Grund einer Sperre, nächstes Spiel und der Verlauf
  # der Kombinationen. Nur für SBK und Admin, nicht für Vereine.
  def correction_flags(license, pair, season_id, female)
    return {} if ph[:admin].blank? && ph[:sbk].blank?

    correction = GfRoleCorrection.new(player, user:, ph:)
    approved = player.gf_base_status(license) == License::APPROVED
    {
      gf_correction: pair && approved ? correction.status(pair) : nil,
      gf_events: player.new_record? ? [] : correction.events(season_id, female)
    }
  end

  # --- intern -------------------------------------------------------------------

  private

  def license_id(license)
    Player.license_entry_id(license)
  end

  def competition_context(license)
    return nil if player.gf_copy?(license) || player.gf_exception?(license)
    return nil if license['season_id'].blank? || license['season_id'].to_i < Setting.current_season_id.to_i

    player.gf_competition_key(license)
  end

  def third_license_message
    text = 'Im Ligenwettbewerb bestehen bereits Erst- und Zweitlizenz. Eine weitere Ligalizenz ist nur mit einer ' \
           'Ausnahme der FD-Administration möglich.'
    admin? ? "#{text} Dafür beim Erteilen eine Begründung der Ausnahme angeben." : text
  end

  # Ausnahme (dritte Ligalizenz, geduldeter Fall § 6.3.c): nur der Admin, mit
  # Begründung, für die Saison der Lizenz. Die Lizenz trägt dann keine
  # Erst-/Zweitlizenz und zählt nicht (PlayerGfLookup#gf_exception?).
  def grant_exception!(license)
    return false unless admin? && exception_reason.present?

    license['gf_exception'] = { 'reason' => exception_reason.to_s.strip, 'created_by' => user&.id,
                                'created_at' => Time.current.iso8601, 'until_season_id' => license['season_id'] }
    true
  end

  def pair_of(license)
    return nil if player.new_record? || license['season_id'].blank?

    GfLicensePair.where(player_id: player.id, season_id: license['season_id'].to_i)
                 .where('erst_license_id = :id OR zweit_license_id = :id', id: license_id(license).to_s)
                 .order(Arel.sql('dissolved_at IS NULL DESC'), created_at: :desc).first
  end

  # Erneute Erteilung nach Zurücksetzen: Rollen des Paars wiederherstellen, eine
  # abweichende Rolle ist ein Tausch.
  def restore_after_reset(pair, license, requested_role)
    current = pair.role_for(license_id(license))
    if requested_role.nil? || requested_role == current
      player.apply_gf_pair_roles(pair, user&.id, source: 'restore', partner_source: 'restore')
      pair.record_event!('restore', created_by: user&.id, reason: 'reapproved')
      return nil
    end

    swap(pair, pair.season_id, pair.female)
  end

  def swap(pair, season_id, female)
    blocked = swap_blocked_reason(pair, season_id, female)
    return blocked if blocked

    form = swap_form_date
    data = manual_event_data(nil)
    data['form_received_on'] = form.iso8601 if form
    pair.swap!(created_by: user&.id, game_operation_id: GfRoleAuthority.for_pair(pair)&.game_operation_id, data:)
    player.apply_gf_pair_roles(pair, user&.id, source: 'swap')
    nil
  end

  # `check_form: false` für die Angaben im Profil: Das Eingangsdatum kennt erst
  # der Tausch selbst.
  def swap_blocked_reason(pair, season_id, female, check_form: true)
    return nil if admin?
    # Mit dem Tauschantrag im SM (#1063) tauscht die SBK nicht mehr direkt.
    return 'Ein Tausch läuft über den Tauschantrag des Vereins im Saisonmanager.' if GfLicenseRequest.enabled?

    unless authority_permitted?(pair)
      return "Den Tausch nimmt die zuständige SBK vor: #{authority_label(pair)}."
    end

    if check_form && (form_blocked = swap_form_blocked_reason(season_id))
      return form_blocked
    end

    if player.gf_swap_count(season_id, female) >= PlayerGfRoles::GF_ROLE_SWAP_LIMIT
      return 'Die Erst-/Zweitlizenz-Zuordnung wurde in dieser Saison bereits getauscht. ' \
             'Ein weiterer Tausch ist nur durch die FD-Administration möglich.'
    end

    nil
  end

  # Tauschfrist am Antrag (#1062 Teil B): Bis zum Tauschantrag im SM (#1063)
  # trägt die SBK das Eingangsdatum des Tauschformulars ein; die Frist
  # (`gf_role_swap_end`, Vorgabe 28.02.) wird daran gemessen, nicht am Tag der
  # Buchung.
  def swap_form_blocked_reason(season_id)
    form = swap_form_date
    return 'Bitte das Eingangsdatum des Tauschformulars angeben.' unless form
    return 'Das Eingangsdatum des Tauschformulars liegt in der Zukunft.' if form > Setting.berlin_today

    swap_end = Setting.deadline_in_season('gf_role_swap_end', season_id)
    return nil unless swap_end && form > swap_end

    "Das Tauschformular ging nach der Tauschfrist ein (#{Setting.deadline_label('gf_role_swap_end')}). " \
      'Ein Tausch ist nur noch durch die FD-Administration möglich.'
  end

  # Offener oder erteilter Zweitlizenz-Antrag zu dieser Lizenz (#1063).
  def second_license_request(license)
    return nil if player.new_record?

    GfLicenseRequest.for_license(player.id, license_id(license))
  end

  # Nach einem abgelehnten Zweitlizenz-Antrag erteilt nur der Admin direkt,
  # solange im Wettbewerb noch eine andere Lizenz besteht.
  def refused_request_message(license)
    request = !admin? && GfLicenseRequest.refused_for(player.id, license)
    return nil unless request && player.gf_refusal_blocks?(license)

    "Der Zweitlizenz-Antrag #{request.number} wurde abgelehnt. Die Lizenz lässt sich erst erteilen, wenn der Verein " \
      'einen neuen Zweitlizenz-Antrag stellt und alle Zustimmungen vorliegen.'
  end

  # Die neue Lizenz erst erteilen, wenn alle Zustimmungen vorliegen; das
  # Kontingent wird nachgeprüft. Admin darf übergehen.
  def second_license_request_blocked(request, license, override)
    return nil if admin? || request.license_id.to_s != license_id(license).to_s || !request.open?
    unless request.status == 'ready'
      return "Der Zweitlizenz-Antrag ist noch nicht vollständig. Es fehlt: #{request.missing_text}."
    end
    return nil if override

    flow = GfLicenseRequestFlow.new(player, user:, ph:)
    flow.quota_reasons(request.team, request.existing_team, request.season_id).first
  end

  # Die neue Lizenz eines schon erteilten Antrags wird erneut erteilt (nach
  # Zurücksetzen oder Wiedereröffnen), die bestehende ist noch beantragt: Bis
  # jetzt zählte die Person nicht (GfQuota#awaiting_pair? liest die Datenbank),
  # in der Zwischenzeit kann ein anderer den Platz bekommen haben
  # (Review 23.12.2026).
  def reapproval_quota_refusal(request, override)
    return nil if admin? || override || !GfLicenseRequest.enabled?

    GfLicenseRequestFlow.new(player, user:, ph:)
                        .quota_reasons(request.team, request.existing_team, request.season_id).first
  end

  # Als Ausnahme erteilt (dritte GF-Lizenz, Fund 27): Ein offener
  # Zweitlizenz-Antrag an der Lizenz endet als normaler Lizenzantrag, sonst
  # bliebe er ohne Gegenstand offen und sperrte weitere Anträge.
  def close_request_on_exception(license)
    request = second_license_request(license)
    return unless request&.open? && request.license_id.to_s == license_id(license).to_s

    license.delete(GfLicenseRequest::LICENSE_KEY)
    request.close!('converted', by: user&.id, reason: 'Als Ausnahme der FD-Administration erteilt (weitere GF-Lizenz).')
  end

  # Erteilung über die Lizenzliste: Der antragstellende Verein bekommt die
  # Abschluss-Mail, nach dem Commit.
  def close_second_license_request(request, license)
    return unless request.open? && request.license_id.to_s == license_id(license).to_s

    license.delete(GfLicenseRequest::LICENSE_KEY)
    request.close!('approved', by: user&.id)
    GfLicenseRequestNotifier.after_commit { GfLicenseRequestNotifier.closed(request.reload) }
  end

  # Herkunft am Ereignis: Antrag im SM bzw. Admin; danach korrigiert nur der
  # Admin (GfRoleCorrection#admin_only?).
  def manual_event_data(request)
    data = {}
    data['gf_license_request_id'] = request.id if request
    data['by_admin'] = true if admin?
    data
  end

  def swap_form_date
    raw = swap_form_received_on
    return nil if raw.blank?

    raw.is_a?(Date) ? raw : Date.iso8601(raw.to_s)
  rescue Date::Error
    nil
  end

  def authority_permitted?(pair)
    GfRoleAuthority.permitted?(ph, GfRoleAuthority.for_pair(pair))
  end

  def authority_label(pair)
    GfRoleAuthority.for_pair(pair)&.label || 'die FD-Administration'
  end

  # Altbestand ohne Paar: Tragen genau zwei erteilte Ligalizenzen schon Erst- und
  # Zweitlizenz, entsteht das Paar aus diesen Rollen (Ereignis `assign`, Grund
  # `legacy`). Den Bestand stellt der Bestandsabgleich nach dem Deployment um;
  # das hier fängt Profile ab, die er noch nicht erreicht hat.
  def adopt_legacy_pair(season_id, female)
    approved = player.gf_league_licenses(season_id, female)
    return nil unless approved.size == 2

    erst = approved.find { |l| l['gf_role'] == 'erstlizenz' }
    zweit = approved.find { |l| l['gf_role'] == 'zweitlizenz' }
    return nil unless erst && zweit

    erst_team = player.gf_team_of(erst)
    zweit_team = player.gf_team_of(zweit)
    pair = GfLicensePair.create!(
      player_id: player.id, season_id:, female:,
      erst_license_id: license_id(erst), erst_team_id: erst_team&.id, erst_club_ids: erst_team&.all_club_ids || [],
      zweit_license_id: license_id(zweit), zweit_team_id: zweit_team&.id,
      zweit_club_ids: zweit_team&.all_club_ids || []
    )
    pair.record_event!('assign', reason: 'legacy')
    # Tausche aus dem Altbestand zählen wie im Bestandsabgleich
    # (GfBestandsabgleich#create_pairs), sonst wäre der Tausch der Saison wieder
    # frei (Review 23.12.2026).
    [erst, zweit].flat_map { |l| Array(l['gf_role_history']) }
                 .select { |h| h.is_a?(Hash) && h['source'] == 'swap' }
                 .each do |h|
      pair.record_event!('swap', created_by: h['created_by'], reason: 'legacy', data: { 'created_at' => h['created_at'] })
    end
    pair
  end

  # Erstzuordnung oder Wiederherstellung nach Transfer. `quota_check`: Mit dem
  # Zweitlizenz-Ablauf (#1063) sperrt das Kontingent (§ 6.6) samt U19-Regel
  # auch hier, etwa nach einem Transfer. Wird die bestehende Lizenz eines
  # erteilten Antrags erteilt, zählt die Person schon und die Prüfung lässt sie
  # durch (GfQuota#blocked_reasons). Admin ausgenommen.
  def create_pair(license, other, requested_role, season_id, female, quota_check: GfLicenseRequest.enabled?,
                  request: nil)
    if quota_check && !admin?
      quota = GfLicenseRequestFlow.new(player, user:, ph:)
                                  .quota_reasons(player.gf_team_of(license), player.gf_team_of(other), season_id)
      return quota.first if quota.any?
    end

    restored = transfer_restore_roles(license, other, season_id, female) ||
               reclassified_restore_roles(license, other, season_id, female, requested_role)
    return restored if restored.is_a?(String)

    if restored
      erst, zweit = restored
      if requested_role && requested_role != (erst.equal?(license) ? 'erstlizenz' : 'zweitlizenz')
        return 'Nach einem Transfer ist nur dieselbe Kombination mit denselben Rollen möglich. ' \
               'Ein Tausch geht erst danach über die Spielermaske.'
      end
      pair = build_pair(erst, zweit, season_id, female, license)
      pair.record_event!('restore', created_by: user&.id, reason: @restore_reason || 'transfer')
    else
      if requested_role.nil?
        return 'Mit dieser Lizenz bestehen zwei Ligalizenzen im Wettbewerb. ' \
               'Bitte festlegen, ob sie Erst- oder Zweitlizenz ist.'
      end
      unless admin?
        blocked = GfLicenseLimits.new(player).pair_blocked_reason(license, other, female)
        return blocked if blocked
      end
      if !admin? && GfLicensePair.counted_for(player.id, season_id, female).exists?
        return 'In dieser Saison bestand bereits eine Kombination aus Erst- und Zweitlizenz (§ 6.5 LZO). ' \
               'Eine neue Kombination ist nur durch die FD-Administration möglich.'
      end

      erst, zweit = requested_role == 'erstlizenz' ? [license, other] : [other, license]
      pair = build_pair(erst, zweit, season_id, female, license)
      pair.record_event!('assign', created_by: user&.id, game_operation_id: pair.assigned_by_game_operation_id,
                                   data: manual_event_data(request))
    end

    player.assign_gf_role(license, pair.role_for(license_id(license)), user&.id,
                          restored ? 'restore' : 'assign')
    player.assign_gf_role(other, pair.role_for(license_id(other)), user&.id, restored ? 'restore' : 'auto')
    nil
  end

  def build_pair(erst, zweit, season_id, female, approving)
    erst_team = player.gf_team_of(erst)
    zweit_team = player.gf_team_of(zweit)
    GfLicensePair.create!(
      player_id: player.id, season_id:, female:,
      erst_license_id: license_id(erst), erst_team_id: erst_team&.id, erst_club_ids: erst_team&.all_club_ids || [],
      zweit_license_id: license_id(zweit), zweit_team_id: zweit_team&.id,
      zweit_club_ids: zweit_team&.all_club_ids || [],
      created_by: user&.id,
      assigned_by_game_operation_id: player.gf_league_of(approving)&.game_operation_id
    )
  end

  # Dieselbe Kombination nach einem nationalen Transfer: Das jüngste Paar der
  # Saison wurde durch einen Transfer aufgelöst, nach seinem Entstehen wurde ein
  # Transferantrag (Typ Transfer) vollzogen, und beide Lizenzen liegen bei den
  # Vereinen, bei denen die jeweilige Rolle vorher bestand. Gibt [erst, zweit]
  # oder nil zurück.
  def transfer_restore_roles(license, other, season_id, female)
    last = GfLicensePair.for_competition(player.id, season_id, female).where.not(dissolved_at: nil)
                        .order(:dissolved_at).last
    return nil unless last && last.dissolved_reason == 'transfer'
    return nil unless transfer_executed_since?(last.created_at)

    team_l = player.gf_team_of(license)
    team_o = player.gf_team_of(other)
    # Dieselben Mannschaften zuerst: Liegen beide Lizenzen bei denselben
    # Vereinen, entschiede sonst die Reihenfolge der Erteilung (Review
    # 23.12.2026).
    return [license, other] if team_l&.id == last.erst_team_id && team_o&.id == last.zweit_team_id
    return [other, license] if team_o&.id == last.erst_team_id && team_l&.id == last.zweit_team_id

    clubs_l = team_l&.all_club_ids || []
    clubs_o = team_o&.all_club_ids || []
    if clubs_l.intersect?(last.erst_club_ids) && clubs_o.intersect?(last.zweit_club_ids)
      [license, other]
    elsif clubs_o.intersect?(last.erst_club_ids) && clubs_l.intersect?(last.zweit_club_ids)
      [other, license]
    end
  end

  # Dieselben zwei Lizenzen bildeten schon ein Paar, das sich ohne Zählung
  # auflöste, weil eine Liga umgestuft wurde (not_league/not_adult): Die Rollen
  # gelten wieder wie vorher, sonst wäre die Umstufung ein Tausch ohne Zählung
  # (Review 23.12.2026). Admin frei. [erst, zweit], ein Absagetext oder nil.
  def reclassified_restore_roles(license, other, season_id, female, requested_role)
    return nil if admin?

    ids = [license_id(license).to_s, license_id(other).to_s].sort
    prior = GfLicensePair.for_competition(player.id, season_id, female)
                         .where(dissolved_reason: GfLicensePair::UNCOUNTED_DISSOLVE_REASONS - ['unmerge'])
                         .order(:dissolved_at).to_a
                         .reverse.find { |p| p.license_ids.map(&:to_s).sort == ids }
    return nil unless prior

    roles = prior.erst_license_id.to_s == license_id(license).to_s ? [license, other] : [other, license]
    if requested_role && requested_role != (roles.first.equal?(license) ? 'erstlizenz' : 'zweitlizenz')
      return 'Diese Kombination bestand schon mit anderen Rollen; sie gelten wieder. Ein Tausch geht über den ' \
             'Tauschantrag.'
    end

    @restore_reason = 'reclassified'
    roles
  end

  def transfer_executed_since?(time)
    # Vollzogen = Status `approved`; der Vollzug schreibt ihn zuletzt
    # (TransferRequest#execute_transfer!), updated_at ist also der Vollzug.
    TransferRequest.where(player_id: player.id, request_type: 'transfer', status: 'approved')
                   .where(updated_at: time..).exists?
  end
end
