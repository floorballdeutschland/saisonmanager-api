require 'test_helper'

class UserTest < ActiveSupport::TestCase
  # Rollen ueber ALLE Spielbetriebe. `permission_hash` hebt eine solche Rolle auf
  # globalen Scope ([0]), und „alle" liest es aus der Datenbank statt aus einer im
  # Code gepflegten ID-Liste -- seit Spielbetriebe ueber die Oberflaeche entstehen
  # (#492), hoerte ein Literal hier mit dem naechsten neuen Spielbetrieb
  # stillschweigend auf, „alle" zu bedeuten.
  def perms_fuer_alle_go(user_group_id)
    go_ids = GameOperation.pluck(:id).sort
    assert go_ids.any?, 'ohne Spielbetriebe im Bestand prueft der Test nichts'

    go_ids.map { |go_id| { 'user_group_id' => user_group_id, 'game_operation_id' => go_id } }
  end

  def build_user(permissions:, teams: [])
    User.create!(
      user_name: "testuser_#{SecureRandom.hex(4)}",
      password: 'password123',
      password_confirmation: 'password123',
      permissions: permissions,
      teams: teams
    )
  end

  # ---------------------------------------------------------------------------
  # permission_hash
  # ---------------------------------------------------------------------------

  test 'permission_hash: leere Permissions ergibt leeren Hash' do
    u = build_user(permissions: [])
    assert_equal({}, u.permission_hash)
  end

  # Ein Vereinsmanager kann sich Mannschaften seines Vereins zuordnen und wird
  # fuer diese wie ein Teammanager behandelt -- ohne zweite Rolle. Sonst liest
  # der ganze Vorstand jede Mannschaftsmail mit, oder das Konto braucht den
  # Umweg ueber ein Downgrade zum TM und zurueck.
  test 'permission_hash: VM mit zugeordneter Mannschaft zaehlt fuer diese als TM' do
    create(:setting, current_season_id: '18')
    verein = create(:club)
    team = create(:team, league: create(:league, :current_season), club: verein)
    u = build_user(permissions: [{ 'user_group_id' => 4, 'club_id' => verein.id }], teams: [team.id])

    assert_equal [team.id], u.permission_hash[:tm]
    assert_equal [verein.id], u.permission_hash[:vm]
  end

  # Die Zuordnung endet am eigenen Verein: Sonst koennte sich ein
  # Vereinsmanager ueber das Team-Array fremde Mannschaften anhaengen.
  test 'permission_hash: die Mannschaft eines fremden Vereins zaehlt nicht' do
    create(:setting, current_season_id: '18')
    verein = create(:club)
    fremdes_team = create(:team, league: create(:league, :current_season), club: create(:club))
    u = build_user(permissions: [{ 'user_group_id' => 4, 'club_id' => verein.id }], teams: [fremdes_team.id])

    assert_nil u.permission_hash[:tm]
  end

  # Die Zuordnung endet am eigenen Verein, und zwar in beide Richtungen: Eine
  # Mannschaft wird spaeter ueber Team#all_club_ids aufgeloest, also ueber
  # Verein UND Spielgemeinschafts-Partner. Eine SG-Mannschaft eines fremden
  # Stammvereins haette darueber den ganzen fremden Verein aufgeschlossen --
  # Spielerprofile, Lizenzdokumente, Spielberichte seiner Spieltage.
  test 'permission_hash: die SG-Mannschaft eines fremden Stammvereins zaehlt nicht' do
    create(:setting, current_season_id: '18')
    partner = create(:club)
    sg_team = create(:team, league: create(:league, :current_season), club: create(:club),
                            syndicate: true, syndicate_clubs: [partner.id])
    u = build_user(permissions: [{ 'user_group_id' => 4, 'club_id' => partner.id }], teams: [sg_team.id])

    assert_nil u.permission_hash[:tm]
  end

  # Gegenstueck: Auch die eigene Mannschaft schliesst nichts Fremdes auf, wenn
  # sie einen fremden Partner traegt.
  test 'permission_hash: die eigene Mannschaft mit fremdem SG-Partner zaehlt nicht' do
    create(:setting, current_season_id: '18')
    verein = create(:club)
    team = create(:team, league: create(:league, :current_season), club: verein,
                         syndicate: true, syndicate_clubs: [create(:club).id])
    u = build_user(permissions: [{ 'user_group_id' => 4, 'club_id' => verein.id }], teams: [team.id])

    assert_nil u.permission_hash[:tm]
  end

  # Eine Spielgemeinschaft zweier eigener Vereine bleibt zulaessig -- sie
  # schliesst nichts auf, was das Konto nicht ohnehin verwaltet.
  test 'permission_hash: eine SG zweier eigener Vereine zaehlt' do
    create(:setting, current_season_id: '18')
    a = create(:club)
    b = create(:club)
    sg_team = create(:team, league: create(:league, :current_season), club: a,
                            syndicate: true, syndicate_clubs: [b.id])
    u = build_user(permissions: [{ 'user_group_id' => 4, 'club_id' => a.id },
                                 { 'user_group_id' => 4, 'club_id' => b.id }],
                   teams: [sg_team.id])

    assert_equal [sg_team.id], u.permission_hash[:tm]
  end

  # Wie beim Teammanager auch: Die Zuordnung gilt fuer die laufende Saison.
  test 'permission_hash: eine Mannschaft der Vorsaison zaehlt nicht mehr' do
    create(:setting, current_season_id: '18')
    verein = create(:club)
    altes_team = create(:team, league: create(:league, game_operation: create(:game_operation), season_id: '17'),
                               club: verein)
    u = build_user(permissions: [{ 'user_group_id' => 4, 'club_id' => verein.id }], teams: [altes_team.id])

    assert_nil u.permission_hash[:tm]
  end

  # Ohne Zuordnung bleibt es beim Vereinsmanager: Die Mannschaftsmails gehen
  # dann weiter ueber den Vereinsverteiler.
  test 'permission_hash: ein VM ohne Mannschaften bleibt ohne TM-Scope' do
    create(:setting, current_season_id: '18')
    verein = create(:club)
    create(:team, league: create(:league, :current_season), club: verein)
    u = build_user(permissions: [{ 'user_group_id' => 4, 'club_id' => verein.id }])

    assert_nil u.permission_hash[:tm]
  end

  test 'permission_hash: Admin mit allen GOs ergibt [0]' do
    perms = perms_fuer_alle_go(1)
    u = build_user(permissions: perms)
    assert_equal [0], u.permission_hash[:admin]
    assert_nil u.permission_hash[:sbk]
    assert_nil u.permission_hash[:vm]
  end

  test 'permission_hash: Admin mit einzelnem GO ergibt spezifische ID' do
    u = build_user(permissions: [{ 'user_group_id' => 1, 'game_operation_id' => 2 }])
    assert_equal [2], u.permission_hash[:admin]
  end

  test 'permission_hash: SBK mit allen GOs ergibt [0]' do
    perms = perms_fuer_alle_go(2)
    u = build_user(permissions: perms)
    assert_equal [0], u.permission_hash[:sbk]
    assert_nil u.permission_hash[:admin]
  end

  test 'permission_hash: SBK für nationales GO (kein state_association_id) ergibt [0]' do
    national_go = GameOperation.create!(name: 'FD Test', short_name: 'FDT', path: 'fd-test', national: true)
    u = build_user(permissions: [{ 'user_group_id' => 2, 'game_operation_id' => national_go.id }])
    assert_equal [0], u.permission_hash[:sbk]
  end

  test 'permission_hash: RSK für nationales GO (kein state_association_id) ergibt [0]' do
    national_go = GameOperation.create!(name: 'FD RSK Test', short_name: 'FDRT', path: 'fd-rsk-test', national: true)
    u = build_user(permissions: [{ 'user_group_id' => 3, 'game_operation_id' => national_go.id }])
    assert_equal [0], u.permission_hash[:rsk]
  end

  test 'permission_hash: SBK für regionales GO (hat state_association_id) behält spezifische ID' do
    sa = StateAssociation.create!(name: 'Test LV', short_name: 'TLV')
    regional_go = GameOperation.create!(name: 'SBK Test', short_name: 'SBT', path: 'sbk-test', state_association: sa)
    u = build_user(permissions: [{ 'user_group_id' => 2, 'game_operation_id' => regional_go.id }])
    assert_equal [regional_go.id], u.permission_hash[:sbk]
  end

  test 'permission_hash: VM mit club_id ergibt club_ids-Array' do
    u = build_user(permissions: [
      { 'user_group_id' => 4, 'club_id' => 42 },
      { 'user_group_id' => 4, 'club_id' => 7 }
    ])
    assert_equal [7, 42], u.permission_hash[:vm]
  end

  test 'permission_hash: RSK mit allen GOs ergibt [0]' do
    perms = perms_fuer_alle_go(3)
    u = build_user(permissions: perms)
    assert_equal [0], u.permission_hash[:rsk]
  end

  test 'permission_hash: RSK mit spezifischen GOs ergibt sortiertes Array' do
    u = build_user(permissions: [
      { 'user_group_id' => 3, 'game_operation_id' => 5 },
      { 'user_group_id' => 3, 'game_operation_id' => 2 }
    ])
    assert_equal [2, 5], u.permission_hash[:rsk]
  end

  test 'permission_hash: Schiri-Rolle erzeugt keinen Hash-Eintrag' do
    u = build_user(permissions: [{ 'user_group_id' => 6 }])
    assert_equal({}, u.permission_hash)
  end

  test 'permission_hash: Mehrere Rollen gleichzeitig werden korrekt getrennt' do
    u = build_user(permissions: [
      { 'user_group_id' => 1, 'game_operation_id' => 1 },
      { 'user_group_id' => 4, 'club_id' => 10 }
    ])
    ph = u.permission_hash
    assert_equal [1], ph[:admin]
    assert_equal [10], ph[:vm]
    assert_nil ph[:sbk]
  end

  # ---------------------------------------------------------------------------
  # permissions_items
  # ---------------------------------------------------------------------------

  test 'permissions_items: Admin bekommt alle admin-gebundenen Menüeinträge' do
    perms = perms_fuer_alle_go(1)
    u = build_user(permissions: perms)
    items = u.permissions_items

    assert items[:menu_item_league_admin]
    assert items[:menu_item_contact_admin]
    assert items[:menu_item_referee_admin]
    assert items[:menu_item_state_association_admin]
    assert items[:menu_item_api_key_admin]
    assert items[:menu_item_season_admin]
    assert items[:admin], 'Admin muss den expliziten admin-Boolean für das Frontend bekommen'
    assert_not items[:login_blocked]
  end

  test 'permissions_items: VM bekommt vm-spezifische Einträge, nicht admin-Einträge' do
    u = build_user(permissions: [{ 'user_group_id' => 4, 'club_id' => 5 }])
    items = u.permissions_items

    assert items[:menu_item_referee_vm]
    assert items[:menu_item_player_admin_vm]
    assert items[:menu_item_user_vm]
    assert_not items[:menu_item_league_admin]
    assert_not items[:menu_item_contact_admin]
    assert_not items[:menu_item_state_association_admin]
    assert_not items[:menu_item_referee_admin]
    assert_not items[:admin], 'VM darf den admin-Boolean nicht bekommen'
    assert_not items[:login_blocked]
  end

  test 'permissions_items: RSK bekommt Schiri-Admin, aber KEINE Ansetzungen' do
    u = build_user(permissions: [{ 'user_group_id' => 3, 'game_operation_id' => 1 }])
    items = u.permissions_items

    assert items[:menu_item_referee_admin]
    # Ansetzungen sind eine eigene Rolle (Ansetzer) – die reine RSK sieht sie nicht.
    assert_not items[:menu_item_referee_assignments]
    assert_not items[:menu_item_league_admin]
    # RSK darf seinen Landesverband NICHT verwalten (nur SBK).
    assert_not items[:menu_item_state_association_sbk]
  end

  test 'permissions_items: Ansetzer bekommt Ansetzungen und Schiri-Admin' do
    sa = create(:state_association, referee_assignment_enabled: true)
    go = create(:game_operation, state_association: sa)
    u = build_user(permissions: [{ 'user_group_id' => 7, 'game_operation_id' => go.id }])
    items = u.permissions_items

    assert items[:menu_item_referee_assignments]
    assert items[:menu_item_referee_availability]
    # Ansetzer braucht (eingeschränkten) Lesezugriff auf die Schiedsrichterdaten.
    assert items[:menu_item_referee_admin]
    assert items[:referee_edit_restricted]
    assert_not items[:referee_can_create]
    assert_not items[:menu_item_league_admin]
  end

  test 'permissions_items: Ansetzer ohne freigeschalteten Landesverband sieht keine Ansetzungen' do
    sa = create(:state_association, referee_assignment_enabled: false)
    go = create(:game_operation, state_association: sa)
    u = build_user(permissions: [{ 'user_group_id' => 7, 'game_operation_id' => go.id }])
    items = u.permissions_items

    assert_not items[:menu_item_referee_assignments]
    assert_not items[:menu_item_referee_availability]
    # Lesezugriff auf die Schiedsrichterdaten bleibt davon unberührt.
    assert items[:menu_item_referee_admin]
  end

  # Die Knöpfe „Deaktivieren"/„Reaktivieren" im Spielerprofil hängen allein an
  # diesem Flag (Frontend: player-edit, canDeactivate/canReactivate). Seit
  # api#530 ordnet den Vereinsbestand der Vereinsmanager, der Teammanager
  # pflegt weiter die E-Mail-Adresse. Ohne diesen Test käme ein
  # wiedereingesetztes `|| ph[:tm].present?` als Knopf zurück, der 403 liefert.
  test 'permissions_items: TM darf nicht deaktivieren, pflegt aber die E-Mail-Adresse' do
    create(:setting, current_season_id: '18')
    league = create(:league, :current_season)
    team = create(:team, league: league)
    tm = build_user(permissions: [{ 'user_group_id' => 5, 'game_operation_id' => league.game_operation_id }],
                    teams: [team.id])
    vm = build_user(permissions: [{ 'user_group_id' => 4, 'club_id' => create(:club).id }])

    assert_not tm.permissions_items[:player_deactivate]
    assert tm.permissions_items[:update_player_email]
    assert vm.permissions_items[:player_deactivate]
  end

  # ---------------------------------------------------------------------------
  # menu_item_team_game_days (Meine Auswärtsspieltage)
  # ---------------------------------------------------------------------------

  def checklist_league(with_checklist:)
    create(:setting, current_season_id: '18')
    sa = create(:state_association)
    sa.checklist_items.create!(question: 'War die Halle rechtzeitig geöffnet?') if with_checklist
    create(:league, game_operation: create(:game_operation, state_association: sa))
  end

  test 'permissions_items: TM sieht Auswärtsspieltage nur mit Spieltagsbericht im Landesverband' do
    league = checklist_league(with_checklist: true)
    team = create(:team, league: league)
    u = build_user(permissions: [{ 'user_group_id' => 5, 'game_operation_id' => league.game_operation_id }],
                   teams: [team.id])

    assert u.permissions_items[:menu_item_team_game_days]
  end

  test 'permissions_items: TM ohne Spieltagsbericht sieht die Auswärtsspieltage nicht' do
    league = checklist_league(with_checklist: false)
    team = create(:team, league: league)
    u = build_user(permissions: [{ 'user_group_id' => 5, 'game_operation_id' => league.game_operation_id }],
                   teams: [team.id])

    assert_not u.permissions_items[:menu_item_team_game_days]
  end

  test 'permissions_items: Zugriff auf die Auswärtsspieltage bleibt ohne Checkliste erlaubt' do
    # Der Berechtigungs-Hash liegt nach dem Login im localStorage. Wird die erste
    # Checklistenfrage mitten in der Saison angelegt, muss die Seite für bereits
    # angemeldete TM/VM erreichbar bleiben (Bestätigungsfenster nur 48 Stunden).
    league = checklist_league(with_checklist: false)
    team = create(:team, league: league)
    tm = build_user(permissions: [{ 'user_group_id' => 5, 'game_operation_id' => league.game_operation_id }],
                    teams: [team.id])
    vm = build_user(permissions: [{ 'user_group_id' => 4, 'club_id' => create(:club).id }])

    assert_not tm.permissions_items[:menu_item_team_game_days]
    assert tm.permissions_items[:page_team_game_days]
    assert vm.permissions_items[:page_team_game_days]
  end

  test 'permissions_items: ohne TM-/VM-Rolle kein Zugriff auf die Auswärtsspieltage' do
    u = build_user(permissions: [{ 'user_group_id' => 2, 'game_operation_id' => 1 }])

    assert_not u.permissions_items[:page_team_game_days]
  end

  test 'permissions_items: VM sieht Auswärtsspieltage über die Teams des eigenen Vereins' do
    league = checklist_league(with_checklist: true)
    club = create(:club)
    create(:team, league: league, club: club)
    u = build_user(permissions: [{ 'user_group_id' => 4, 'club_id' => club.id }])

    assert u.permissions_items[:menu_item_team_game_days]
  end

  test 'permissions_items: VM mit Teams nur in Ligen ohne Checkliste sieht die Auswärtsspieltage nicht' do
    league = checklist_league(with_checklist: false)
    club = create(:club)
    create(:team, league: league, club: club)
    # Zweiter Landesverband MIT Checkliste, aber ohne Team dieses Vereins.
    other_sa = create(:state_association)
    other_sa.checklist_items.create!(question: 'War die Halle rechtzeitig geöffnet?')
    create(:league, game_operation: create(:game_operation, state_association: other_sa))
    u = build_user(permissions: [{ 'user_group_id' => 4, 'club_id' => club.id }])

    assert_not u.permissions_items[:menu_item_team_game_days]
  end

  test 'permissions_items: VM mit Teams nur in vergangenen Saisons sieht die Auswärtsspieltage nicht' do
    # Der Verein hat die Checkliste in der Vorsaison durchlaufen, spielt aber in
    # der aktuellen Saison (noch) nicht – dann ist nichts zu bestätigen.
    create(:setting, current_season_id: '18')
    sa = create(:state_association)
    sa.checklist_items.create!(question: 'War die Halle rechtzeitig geöffnet?')
    go = create(:game_operation, state_association: sa)
    club = create(:club)
    create(:team, league: create(:league, :previous_season, game_operation: go), club: club)
    u = build_user(permissions: [{ 'user_group_id' => 4, 'club_id' => club.id }])

    assert_not u.permissions_items[:menu_item_team_game_days]
  end

  test 'permission_hash: Ansetzer mit allen GOs ergibt [0]' do
    perms = perms_fuer_alle_go(7)
    u = build_user(permissions: perms)
    assert_equal [0], u.permission_hash[:ansetzer]
  end

  test 'permission_hash: Ansetzer mit spezifischen GOs ergibt sortiertes Array' do
    u = build_user(permissions: [
      { 'user_group_id' => 7, 'game_operation_id' => 5 },
      { 'user_group_id' => 7, 'game_operation_id' => 2 }
    ])
    assert_equal [2, 5], u.permission_hash[:ansetzer]
  end

  test 'permissions_items: kombinierte RSK+Ansetzer-Rolle bekommt beide Funktionen' do
    sa = create(:state_association, referee_assignment_enabled: true)
    go = create(:game_operation, state_association: sa)
    u = build_user(permissions: [
      { 'user_group_id' => 3, 'game_operation_id' => go.id },
      { 'user_group_id' => 7, 'game_operation_id' => go.id }
    ])
    items = u.permissions_items

    assert items[:menu_item_referee_admin]
    assert items[:menu_item_referee_assignments]
  end

  test 'permissions_items: regionaler SBK bekommt den eigenen LV-Verwaltungseintrag' do
    sa = StateAssociation.create!(name: 'SBK-LV Test', short_name: 'SLT')
    regional_go = GameOperation.create!(name: 'SBK Region', short_name: 'SBR', path: 'sbk-region',
                                        state_association: sa)
    u = build_user(permissions: [{ 'user_group_id' => 2, 'game_operation_id' => regional_go.id }])
    items = u.permissions_items

    assert items[:menu_item_state_association_sbk]
    assert_not items[:menu_item_state_association_admin]
  end

  test 'permissions_items: SBK sieht Verfahrensvorschläge nur bei manueller Verfahrenseröffnung' do
    sa = StateAssociation.create!(name: 'Verfahren LV', short_name: 'VLV', manual_proceeding_creation: true)
    go = GameOperation.create!(name: 'Verfahren Region', short_name: 'VFR', path: 'verfahren-region',
                               state_association: sa)
    u = build_user(permissions: [{ 'user_group_id' => 2, 'game_operation_id' => go.id }])

    assert u.permissions_items[:menu_item_proceeding_proposal_admin]
  end

  test 'permissions_items: SBK ohne manuelle Verfahrenseröffnung sieht keine Verfahrensvorschläge' do
    sa = StateAssociation.create!(name: 'Auto LV', short_name: 'ALV', manual_proceeding_creation: false)
    go = GameOperation.create!(name: 'Auto Region', short_name: 'AUR', path: 'auto-region',
                               state_association: sa)
    u = build_user(permissions: [{ 'user_group_id' => 2, 'game_operation_id' => go.id }])

    assert_not u.permissions_items[:menu_item_proceeding_proposal_admin]
    # Die übrigen SBK-Menüpunkte bleiben unberührt.
    assert u.permissions_items[:menu_item_transfer_requests_sbk]
  end

  test 'permissions_items: Zweitlizenz-Anträge nur bei eingeschaltetem Ablauf oder offenen Anträgen (#1063)' do
    create(:setting) if Setting.current.nil?
    Setting.flush_current_cache
    u = build_user(permissions: perms_fuer_alle_go(1))
    assert_not u.permissions_items[:menu_item_gf_requests]

    Setting.current.update!(gf_license_requests_enabled: true)
    Setting.flush_current_cache
    assert u.permissions_items[:menu_item_gf_requests]
  end

  test 'permissions_items: Admin sieht Verfahrensvorschläge unabhängig vom Landesverband' do
    perms = perms_fuer_alle_go(1)
    u = build_user(permissions: perms)

    assert u.permissions_items[:menu_item_proceeding_proposal_admin]
  end

  test 'permissions_items: globale SBK sieht Verfahrensvorschläge, sobald ein LV sie nutzt' do
    perms = perms_fuer_alle_go(2)
    u = build_user(permissions: perms)

    assert_not u.permissions_items[:menu_item_proceeding_proposal_admin]

    StateAssociation.create!(name: 'Globaler LV', short_name: 'GLV', manual_proceeding_creation: true)

    assert u.permissions_items[:menu_item_proceeding_proposal_admin]
  end

  test 'permissions_items: regionaler RSK bekommt KEINEN LV-Verwaltungseintrag' do
    sa = StateAssociation.create!(name: 'RSK-LV Test', short_name: 'RLT')
    regional_go = GameOperation.create!(name: 'RSK Region', short_name: 'RSR', path: 'rsk-region',
                                        state_association: sa)
    u = build_user(permissions: [{ 'user_group_id' => 3, 'game_operation_id' => regional_go.id }])
    items = u.permissions_items

    assert_not items[:menu_item_state_association_sbk]
    assert_not items[:menu_item_state_association_admin]
  end

  test 'permissions_items: Schiri-only bekommt nur Profil-Zugriff' do
    u = build_user(permissions: [{ 'user_group_id' => 6 }])
    items = u.permissions_items

    assert items[:menu_item_referee_profile]
    assert items[:show_page_referee_profile]
    assert_not items[:login_blocked]
    assert_nil items[:menu_item_league_admin]
  end

  test 'permissions_items: TM ohne Teams in aktueller Saison ist login_blocked' do
    u = build_user(
      permissions: [{ 'user_group_id' => 5 }],
      teams: []
    )
    items = u.permissions_items

    assert items[:login_blocked]
  end

  # --- Phase 2 Extensions ---

  test 'club_ids: VM-Nutzer gibt permission_hash[:vm] zurück' do
    u = build_user(permissions: [
      { 'user_group_id' => 4, 'club_id' => 15 },
      { 'user_group_id' => 4, 'club_id' => 3 }
    ])
    assert_equal u.permission_hash[:vm], u.club_ids
    assert_equal [3, 15], u.club_ids
  end

  test 'club_ids: Admin gibt nil/leeres Ergebnis zurück (kein :vm im Hash)' do
    perms = perms_fuer_alle_go(1)
    u = build_user(permissions: perms)
    assert_nil u.club_ids
  end

  test 'club_ids: SBK gibt nil/leeres Ergebnis zurück (kein :vm im Hash)' do
    perms = perms_fuer_alle_go(2)
    u = build_user(permissions: perms)
    assert_nil u.club_ids
  end

  # Die Vereinsverwaltung gruppiert nach Landesverband, nicht mehr nach
  # Spielbetrieb – die Zahl der Gruppen richtet sich deshalb nach den
  # Landesverbänden. Leere Landesverbände bleiben dabei sichtbar, damit ein
  # Verband ohne Vereine nicht samt Anlege-Knopf aus der Verwaltung fällt.
  #
  # game_operation_id 0 = global. Die vorherige Fassung zaehlte stattdessen eine
  # feste ID-Liste auf; diese IDs gibt es als Fixture nicht, der Zugriff war also
  # in Wahrheit leer und die Zusicherung hing an den Platzhalter-Fixtures.
  test 'Club.admin_user_clubs: globaler Admin erhält Einträge für alle Landesverbände' do
    create(:setting, current_season_id: '18')
    lv_a = create(:state_association, name: 'LV A')
    lv_b = create(:state_association, name: 'LV B')
    # Alle vorhandenen Spielbetriebe auf LV A, mehrere davon also am selben
    # Verband. Das legt die Validierung nicht mehr an (GameOperation validiert
    # state_association_id auf Eindeutigkeit); die Gruppierung muss den Fall
    # trotzdem vertragen, denn sie liest Altbestand. Darum ohne Validierung.
    GameOperation.find_each do |go|
      go.state_association = lv_a
      go.save(validate: false)
    end
    create(:game_operation, state_association_id: lv_b.id)

    admin = build_user(permissions: [{ 'user_group_id' => 1, 'game_operation_id' => 0 }])

    # Ein Landesverband je Gruppe – auch ohne Vereine, und unabhängig davon, wie
    # viele Spielbetriebe an ihm hängen.
    group_names = Club.admin_user_clubs(admin).map { |g| g[:name] }
    assert_equal ['LV A', 'LV B'], group_names
  end

  test 'permission_hash: deterministisch – gleicher Nutzer ergibt immer denselben Hash' do
    u = build_user(permissions: [
      { 'user_group_id' => 1, 'game_operation_id' => 3 },
      { 'user_group_id' => 4, 'club_id' => 7 }
    ])
    first_call  = u.permission_hash
    second_call = u.permission_hash
    assert_equal first_call, second_call
  end

  test 'permissions_items: das Recht auf den Status TRANSFER gibt es nicht mehr' do
    # Der Status wird nur noch beim Transfer-Vollzug gesetzt
    # (TransferRequest#invalidate_licenses!), von Hand gar nicht mehr. Weder
    # Admin noch sonst jemand bekommt dafür ein Recht.
    u = build_user(permissions: [{ 'user_group_id' => 1, 'game_operation_id' => 0 }])
    assert_not u.permissions_items.key?(:player_set_license_to_transfer)
  end

  test 'permissions_items: Admin und SBK dürfen Lizenzen löschen' do
    admin = build_user(permissions: [{ 'user_group_id' => 1, 'game_operation_id' => 0 }])
    assert admin.permissions_items[:player_delete_license]

    sbk = build_user(permissions: [{ 'user_group_id' => 2, 'game_operation_id' => 3 }])
    assert sbk.permissions_items[:player_delete_license]
  end

  test 'permissions_items: Admin und SBK dürfen Lizenzen zurücksetzen' do
    admin = build_user(permissions: [{ 'user_group_id' => 1, 'game_operation_id' => 0 }])
    assert admin.permissions_items[:player_reset_license]

    sbk = build_user(permissions: [{ 'user_group_id' => 2, 'game_operation_id' => 3 }])
    assert sbk.permissions_items[:player_reset_license]
  end

  test 'permissions_items: nur Admin darf kostenfrei ablehnen' do
    admin = build_user(permissions: [{ 'user_group_id' => 1, 'game_operation_id' => 0 }])
    assert admin.permissions_items[:player_free_reject_license]

    sbk = build_user(permissions: [{ 'user_group_id' => 2, 'game_operation_id' => 0 }])
    assert_not sbk.permissions_items[:player_free_reject_license]

    vm = build_user(permissions: [{ 'user_group_id' => 4, 'club_id' => 99 }])
    assert_not vm.permissions_items[:player_free_reject_license]
  end

  test 'permissions_items: Vereins- und Teammanager dürfen KEINE Lizenzen zurücksetzen' do
    vm = build_user(permissions: [{ 'user_group_id' => 4, 'club_id' => 99 }])
    assert_not vm.permissions_items[:player_reset_license]

    tm = build_user(permissions: [{ 'user_group_id' => 5, 'club_id' => 99 }])
    assert_not tm.permissions_items[:player_reset_license]
  end

  test 'permissions_items: Vereins- und Teammanager dürfen KEINE Lizenzen löschen' do
    vm = build_user(permissions: [{ 'user_group_id' => 4, 'club_id' => 99 }])
    assert_not vm.permissions_items[:player_delete_license]

    tm = build_user(permissions: [{ 'user_group_id' => 5, 'club_id' => 99 }])
    assert_not tm.permissions_items[:player_delete_license]
  end

  # ---------------------------------------------------------------------------
  # self.login (ausschliesslich Benutzername)
  # ---------------------------------------------------------------------------

  test 'login: per Benutzername' do
    u = build_user(permissions: [])
    u.update_columns(last_login_at: nil)
    assert_equal u.id, User.login(u.user_name, 'password123')&.id
    # Der Zeitstempel ist die Grundlage des Inaktiv-Status und wird ausser hier
    # nirgends im Login-Pfad gesetzt.
    assert_not_nil u.reload.last_login_at
  end

  test 'login: falsches Passwort schlaegt fehl' do
    u = build_user(permissions: [])
    u.update_columns(last_login_at: nil)
    assert_nil User.login(u.user_name, 'falsch')
    assert_nil u.reload.last_login_at
  end

  test 'login: unbekannter Benutzername ergibt nil' do
    assert_nil User.login("gibtsnicht_#{SecureRandom.hex(4)}", 'password123')
  end

  # Regressionstest zum Entfernen des MD5-Migrationszweigs: Ein leerer
  # password_digest war dessen Einstiegsbedingung. Weil er die laengst
  # entfernte Spalte users.old_password las, endete dieser Fall in einem
  # NoMethodError und damit in einem 500. Jetzt wird das Konto abgewiesen.
  #
  # Die Spalte laesst NULL zu, die Anwendung erzeugt solche Konten aber nicht
  # selbst: has_secure_password validiert bei jedem Speichern, deshalb braucht
  # der Test update_columns.
  test 'login: Konto ohne password_digest ergibt nil' do
    u = build_user(permissions: [])
    u.update_columns(password_digest: nil)

    assert_nil User.login(u.user_name, 'password123')
  end

  # Archivierte Konten weist der SessionsController ab; User.login findet sie
  # weiterhin, darf aber ihr last_login_at nicht anfassen, weil der
  # Inaktiv-Status darauf aufbaut.
  test 'login: archiviertes Konto behaelt sein last_login_at' do
    u = build_user(permissions: [])
    stamp = 3.years.ago.change(usec: 0)
    u.update_columns(last_login_at: stamp, archived_at: Time.current)

    found = User.login(u.user_name, 'password123')

    assert_equal u.id, found&.id
    assert found.archived?
    assert_equal stamp.to_i, u.reload.last_login_at.to_i
  end

  # Die folgenden drei Faelle sperrten Konten mit GUELTIGEM Passwort aus, weil
  # der Rueckgabewert von update (Validierung ueber den ganzen Datensatz) ueber
  # die Anmeldung entschied. Ohne Log und ohne Sentry, also nicht von einem
  # Tippfehler zu unterscheiden. Sie legen fest, dass fremde Felder die
  # Anmeldung nicht mehr verhindern.
  #
  # Alle drei brauchen update_columns: Genau diese Zustaende laesst die
  # Anwendung selbst nicht entstehen, es sind Altbestaende bzw. Importe.

  test 'login: Altname mit Rand-Whitespace und CI-Dublette sperrt nicht aus' do
    base = "padded#{SecureRandom.hex(4)}"
    a = build_user(permissions: [])
    # normalize_user_name strippt beim Speichern und setzt damit selbst
    # user_name_changed?, wodurch die Uniqueness-Pruefung trotz ihres Gates
    # greift. Die Dublette in anderer Schreibweise laesst sie dann anschlagen.
    a.update_columns(user_name: " #{base} ")
    b = build_user(permissions: [])
    b.update_columns(user_name: base.upcase)

    assert_equal a.id, User.login(" #{base} ".downcase, 'password123')&.id
  end

  test 'login: Altname mit Umlaut und Rand-Whitespace sperrt nicht aus' do
    u = build_user(permissions: [])
    # Gleiche Mechanik, hier schlaegt der Format-Validator an (Umlaut).
    padded = " möller#{SecureRandom.hex(4)} "
    u.update_columns(user_name: padded)

    # Gesucht wird mit dem gespeicherten Namen einschliesslich Rand-Whitespace:
    # Die Abfrage vergleicht LOWER(user_name) unveraendert, ein getrimmter
    # Suchbegriff findet die Zeile also gar nicht erst.
    assert_equal u.id, User.login(padded.downcase, 'password123')&.id
  end

  test 'login: unbekannte Sprache sperrt nicht aus' do
    u = build_user(permissions: [])
    # Der language-Validator hat bewusst kein if-Gate, greift also bei jedem
    # Speichern. Ein Importwert ausserhalb de/en genuegte zum Aussperren.
    u.update_columns(language: 'fr')

    assert_equal u.id, User.login(u.user_name, 'password123')&.id
  end

  test 'login: E-Mail-Adresse ist keine Login-Kennung' do
    u = build_user(permissions: [])
    u.update!(email: 'login.test@example.com')
    assert_nil User.login('login.test@example.com', 'password123')
  end

  test 'login: auch eine eindeutige E-Mail-Adresse wird nicht akzeptiert' do
    # Frueher genuegte Eindeutigkeit fuer den E-Mail-Login. Das Verhalten kippte
    # still, sobald ein zweites Konto dieselbe Adresse bekam.
    u = build_user(permissions: [])
    u.update!(email: 'einmalig@example.com')
    assert_equal 1, User.where('LOWER(email) = ?', 'einmalig@example.com').count
    assert_nil User.login('einmalig@example.com', 'password123')
  end

  test 'login: mehrfach vergebene E-Mail stoert den Benutzernamen-Login nicht' do
    a = build_user(permissions: [])
    b = build_user(permissions: [])
    a.update!(email: 'shared@example.com')
    b.update!(email: 'shared@example.com')
    assert_equal a.id, User.login(a.user_name, 'password123')&.id
    assert_equal b.id, User.login(b.user_name, 'password123')&.id
  end

  test 'login: leere Eingabe ergibt nil' do
    assert_nil User.login('', 'password123')
    assert_nil User.login('irgendwer', '')
  end

  test 'login: Benutzername ist kleinschreibungsneutral' do
    u = User.create!(
      user_name: "MixedCase_#{SecureRandom.hex(4)}",
      password: 'password123',
      password_confirmation: 'password123',
      permissions: [],
      teams: []
    )
    # Der SessionsController schreibt die Eingabe klein; der gemischt
    # geschriebene Bestandsname muss trotzdem gefunden werden.
    assert_equal u.id, User.login(u.user_name.downcase, 'password123')&.id
    # Der gespeicherte Name behält seine Schreibweise (kein Zwangs-Downcase).
    assert_equal u.user_name, u.reload.user_name
  end

  test 'login: last_login_at-Update scheitert nicht an bestehender CI-Dublette' do
    a = build_user(permissions: [])
    # Zweites Konto mit gleichem Namen in anderer Schreibweise, unter Umgehung
    # der Eindeutigkeitsprüfung (simuliert Altbestand von vor deren Einführung).
    b = a.dup
    b.user_name = a.user_name.upcase
    b.save!(validate: false)
    # Der Login stempelt last_login_at; die Uniqueness darf dabei NICHT greifen,
    # sonst würde das Konto ausgesperrt.
    assert_not_nil User.login(a.user_name.downcase, 'password123')
  end

  # ---------------------------------------------------------------------------
  # user_name-Format / Eindeutigkeit
  # ---------------------------------------------------------------------------

  test 'user_name: Groß- und Kleinbuchstaben sind erlaubt' do
    u = User.new(
      user_name: "MaxMuster_#{SecureRandom.hex(4)}",
      password: 'password123',
      password_confirmation: 'password123',
      permissions: [],
      teams: []
    )
    assert u.valid?, u.errors.full_messages.join(', ')
  end

  test 'user_name: Umlaute werden abgelehnt' do
    u = User.new(
      user_name: "möller_#{SecureRandom.hex(4)}",
      password: 'password123',
      password_confirmation: 'password123',
      permissions: [],
      teams: []
    )
    assert_not u.valid?
    assert u.errors[:user_name].present?
  end

  test 'user_name: doppelter Name wird kleinschreibungsneutral abgelehnt' do
    base = "dupcheck#{SecureRandom.hex(4)}"
    User.create!(
      user_name: base.capitalize,
      password: 'password123',
      password_confirmation: 'password123',
      permissions: [],
      teams: []
    )
    dup = User.new(
      user_name: base,
      password: 'password123',
      password_confirmation: 'password123',
      permissions: [],
      teams: []
    )
    assert_not dup.valid?
    assert dup.errors[:user_name].present?
  end

  # Die Liste aller Spielbetriebe stand als Literal im Code ([1..6, 8..11]).
  # Seit sie ueber die Oberflaeche entstehen (#492), verschiebt jeder neue den
  # Vergleich: Eine Rolle, die jeden einzelnen Spielbetrieb aufzaehlt statt `0`
  # zu tragen, fiel mit dem naechsten neuen aus dem globalen Scope -- und verlor
  # damit auch den Menuepunkt, ueber den sie ihn angelegt hat.
  test 'eine Rolle ueber alle vorhandenen Spielbetriebe ist global, unabhaengig von den IDs' do
    create(:setting)
    create_list(:game_operation, 2)

    admin = build_user(permissions: perms_fuer_alle_go(1))

    assert_equal [0], admin.permission_hash[:admin]
    assert admin.permissions_items[:menu_item_game_operation_admin]

    # Und nach einem weiteren Spielbetrieb ebenso. Der Haken in GameOperation
    # haengt an `after_commit` und feuert im Test nicht (transaktional), deshalb
    # den Request-Zwischenspeicher hier von Hand leeren.
    create(:game_operation)
    Current.reset_association_structure

    admin = build_user(permissions: perms_fuer_alle_go(1))

    assert_equal [0], admin.permission_hash[:admin],
                 'ein neu angelegter Spielbetrieb darf eine Rolle ueber alle nicht aus dem globalen Scope werfen'
  end
end
