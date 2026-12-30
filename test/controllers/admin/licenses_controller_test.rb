require 'test_helper'

module Admin
  class LicensesControllerTest < ActionDispatch::IntegrationTest
    def login_as(user)
      post '/api/v2/login', params: { username: user.user_name, password: 'password123' }
      assert_response :success
    end

    setup do
      @setting = create(:setting, current_season_id: '18')

      # GOs müssen eine state_association haben – sonst löst sich das SBK-Permission
      # auf [0] (global) auf, weil GOs ohne state_association als national gelten.
      @sa1 = create(:state_association)
      @sa2 = create(:state_association)
      @go1 = GameOperation.create!(name: "GO1 #{SecureRandom.hex(4)}", short_name: "G1#{SecureRandom.hex(2)}",
                                   state_association: @sa1)
      @go2 = GameOperation.create!(name: "GO2 #{SecureRandom.hex(4)}", short_name: "G2#{SecureRandom.hex(2)}",
                                   state_association: @sa2)

      @club1 = create(:club)
      @club2 = create(:club)

      @league_go1 = create(:league, game_operation: @go1, season_id: '18')
      @team_go1   = create(:team,   league: @league_go1, club: @club1)

      @league_go2 = create(:league, game_operation: @go2, season_id: '18')
      @team_go2   = create(:team,   league: @league_go2, club: @club2)

      @league_prev = create(:league, game_operation: @go1, season_id: '17')
      @team_prev   = create(:team,   league: @league_prev, club: @club1)

      @admin = create(:user, :admin)
      @sbk   = create(:user, :sbk_scoped, game_operation_id: @go2.id)
      @vm    = create(:user, :vm, club_id: @club1.id)

      @player_go1  = create(:player, with_licenses: [{ team: @team_go1,  status: License::APPROVED, season_id: '18' }])
      @player_go2  = create(:player, with_licenses: [{ team: @team_go2,  status: License::APPROVED, season_id: '18' }])
      @player_prev = create(:player, with_licenses: [{ team: @team_prev, status: License::APPROVED, season_id: '17' }])
    end

    test 'GET as admin returns 200 with array' do
      login_as(@admin)
      get '/api/v2/admin/licenses'
      assert_response :success
      assert_kind_of Array, JSON.parse(response.body)
    end

    test 'GET with season_id filter returns licenses for that season only' do
      login_as(@admin)
      get '/api/v2/admin/licenses', params: { season_id: '17' }
      assert_response :success
      body = JSON.parse(response.body)
      assert_kind_of Array, body
      assert_equal ['17'], body.map { |r| r['season_id'].to_s }.uniq,
                   'only previous-season licenses should be returned'
      player_ids = body.map { |r| r['player_id'] }
      assert_includes     player_ids, @player_prev.id
      assert_not_includes player_ids, @player_go1.id
      assert_not_includes player_ids, @player_go2.id
    end

    test 'GET as SBK scoped to go2 returns only go2 licenses' do
      login_as(@sbk)
      get '/api/v2/admin/licenses'
      assert_response :success
      body = JSON.parse(response.body)
      assert_kind_of Array, body
      player_ids = body.map { |r| r['player_id'] }
      assert_includes     player_ids, @player_go2.id, 'go2 player should be present'
      assert_not_includes player_ids, @player_go1.id, 'go1 player must not appear for go2-scoped SBK'
      assert_equal [@go2.id], body.map { |r| r['game_operation_id'] }.uniq
    end

    test 'GET as VM returns 403' do
      login_as(@vm)
      get '/api/v2/admin/licenses'
      assert_response :forbidden
    end

    # Eine Mannschaft, die über cup_leagues in einem Pokal eines fremden
    # Spielbetriebs spielt: Für die SBK dieses Wettbewerbs steckt ihre Hauptliga
    # nicht in `leagues`, der Verein muss trotzdem an der Zeile stehen.
    test 'Verein steht an der Zeile einer per cup_leagues aufgenommenen Mannschaft' do
      cup = create(:league, game_operation: @go2, season_id: '18')
      @team_go1.update!(cup_leagues: [cup.id])
      login_as(@sbk)

      get '/api/v2/admin/licenses'

      assert_response :success
      row = JSON.parse(response.body).find { |r| r['player_id'] == @player_go1.id }
      assert_not_nil row, 'die Mannschaft muss in der Lizenzübersicht des Pokals erscheinen'
      assert_equal @club1.id, row['club_id']
      assert_equal @club1.name, row['club_name']
    end

    # -------------------------------------------------------------------------
    # license_type — Haupt-/Zusatzlizenz-Bestimmung (#291)
    # -------------------------------------------------------------------------

    test 'Hauptlizenz ist die höhere Liga – Bundesliga ("1") vor Regionalliga ("rl")' do
      buli_league = create(:league, game_operation: @go1, season_id: '18', league_class_id: '1fbl')
      buli_team   = create(:team, league: buli_league, club: @club1)
      rl_league   = create(:league, game_operation: @go1, season_id: '18', league_class_id: 'rl')
      rl_team     = create(:team, league: rl_league, club: @club1)

      create(:player, with_licenses: [
        { team: buli_team, status: License::APPROVED, season_id: '18' },
        { team: rl_team,   status: License::APPROVED, season_id: '18' }
      ])

      login_as(@admin)
      get '/api/v2/admin/licenses', params: { season_id: '18' }
      assert_response :success
      rows = JSON.parse(response.body)

      buli_row = rows.find { |r| r['team_id'] == buli_team.id }
      rl_row   = rows.find { |r| r['team_id'] == rl_team.id }
      refute_nil buli_row, '1.-Bundesliga-Zeile muss vorhanden sein'
      refute_nil rl_row,   'Regionalliga-Zeile muss vorhanden sein'
      assert_equal 'primary',   buli_row['license_type'], '1. Bundesliga muss Hauptlizenz sein'
      assert_equal 'secondary', rl_row['license_type'],   'Regionalliga (nicht-numerisch "rl") muss Zusatzlizenz sein'
    end

    test 'Bei gleicher Ligastufe ist die früher genehmigte Lizenz die Hauptlizenz' do
      league_a = create(:league, game_operation: @go1, season_id: '18', league_class_id: '2fbl')
      team_a   = create(:team, league: league_a, club: @club1)
      league_b = create(:league, game_operation: @go1, season_id: '18', league_class_id: '2fbl')
      team_b   = create(:team, league: league_b, club: @club1)

      create(:player, with_licenses: [
        { team: team_a, status: License::APPROVED, season_id: '18', created_at: 10.days.ago.iso8601 },
        { team: team_b, status: License::APPROVED, season_id: '18', created_at: 2.days.ago.iso8601 }
      ])

      login_as(@admin)
      get '/api/v2/admin/licenses', params: { season_id: '18' }
      assert_response :success
      rows = JSON.parse(response.body)

      row_a = rows.find { |r| r['team_id'] == team_a.id }
      row_b = rows.find { |r| r['team_id'] == team_b.id }
      assert_equal 'primary',   row_a['license_type'], 'früher genehmigte Lizenz ist Hauptlizenz'
      assert_equal 'secondary', row_b['license_type'], 'später genehmigte Lizenz ist Zusatzlizenz'
    end

    # Die Ligaklasse entscheidet zuerst, also gewann vor diesem Test eine tote
    # Lizenz in der hoeheren Klasse die Wahl, und der Verband sah seine
    # erteilte Lizenz grundlos als "Zusatzlizenz". Auf Produktiv traf das am
    # 18.09.2026 sieben Spieler. Seit #787 steht die geloeschte Zeile in der
    # Liste, traegt aber kein Etikett.
    test 'eine gelöschte Lizenz in der höheren Liga nimmt der erteilten die Hauptlizenz nicht' do
      rl_league = create(:league, game_operation: @go1, season_id: '18', league_class_id: 'rl')
      rl_team   = create(:team, league: rl_league, club: @club1)
      vl_league = create(:league, game_operation: @go1, season_id: '18', league_class_id: 'vl')
      vl_team   = create(:team, league: vl_league, club: @club1)

      create(:player, with_licenses: [
        { team: rl_team, status: License::DELETED,  season_id: '18' },
        { team: vl_team, status: License::APPROVED, season_id: '18' }
      ])

      login_as(@admin)
      get '/api/v2/admin/licenses', params: { season_id: '18' }
      assert_response :success
      rows = JSON.parse(response.body)

      assert_nil rows.find { |r| r['team_id'] == rl_team.id }['license_type'],
                 'eine gelöschte Lizenz nimmt an der Wahl nicht teil'
      assert_equal 'primary', rows.find { |r| r['team_id'] == vl_team.id }['license_type'],
                   'die einzige erteilte Lizenz des Spielers ist seine Hauptlizenz'
    end

    # Seit die Uebersicht abgelehnte Antraege zeigt, braucht die Zeile ein
    # Etikett. Es bleibt LEER: "Hauptlizenz" waere eine Zusage, die der Status
    # gerade widerruft, "Zusatzlizenz" die Aussage, die Hauptlizenz liege
    # woanders. Daran haengen der Filter "nur Zusatzlizenzen" und die
    # CSV-Ausfuhr, aus der abgerechnet wird.
    test 'ein abgelehnter Antrag traegt kein Etikett' do
      rl_league = create(:league, game_operation: @go1, season_id: '18', league_class_id: 'rl')
      rl_team   = create(:team, league: rl_league, club: @club1)
      vl_league = create(:league, game_operation: @go1, season_id: '18', league_class_id: 'vl')
      vl_team   = create(:team, league: vl_league, club: @club1)

      create(:player, with_licenses: [
        { team: rl_team, status: License::DENIED,   season_id: '18' },
        { team: vl_team, status: License::APPROVED, season_id: '18' }
      ])

      login_as(@admin)
      get '/api/v2/admin/licenses', params: { season_id: '18' }
      rows = JSON.parse(response.body)

      rl_row = rows.find { |r| r['team_id'] == rl_team.id }
      vl_row = rows.find { |r| r['team_id'] == vl_team.id }
      refute_nil rl_row, 'Aufbau: der abgelehnte Antrag steht in der Liste'
      refute_nil vl_row

      assert_nil rl_row['license_type']
      assert_equal 'primary', vl_row['license_type']
    end

    # Massgeblich ist der Status OHNE Sperre: Eine gesperrte Lizenz ist erteilt.
    # Waehlte die Wahl nach dem aktuellen Status, wanderte das Abzeichen fuer
    # die Dauer der Sperre auf eine andere Lizenz und danach zurueck.
    test 'eine gesperrte Lizenz bleibt die Hauptlizenz' do
      rl_league = create(:league, game_operation: @go1, season_id: '18', league_class_id: 'rl')
      rl_team   = create(:team, league: rl_league, club: @club1)
      vl_league = create(:league, game_operation: @go1, season_id: '18', league_class_id: 'vl')
      vl_team   = create(:team, league: vl_league, club: @club1)

      player = create(:player, with_licenses: [
        { team: rl_team, status: License::APPROVED, season_id: '18' },
        { team: vl_team, status: License::APPROVED, season_id: '18' }
      ])
      # deep_dup + update!: Eine In-Place-Mutation der JSONB-Spalte markiert sie
      # nicht als geaendert und wuerde von save! stillschweigend verworfen.
      licenses = player.licenses.deep_dup
      licenses.first['history'] << { 'license_status_id' => License::SUSPENDED,
                                     'created_at' => Time.current.iso8601 }
      player.update!(licenses: licenses)
      # Die Sperre selbst: Erst sie faerbt die Zeile in der Liste auf
      # "gesperrt". Der History-Eintrag darueber ist das, was den aktuellen vom
      # Basis-Status trennt -- genau die Unterscheidung, die hier zaehlt.
      PlayerSuspension.create!(player:, team_id: rl_team.id,
                               valid_from: 1.day.ago.to_date, valid_until: 1.month.from_now.to_date)

      login_as(@admin)
      get '/api/v2/admin/licenses', params: { season_id: '18' }
      rows = JSON.parse(response.body)

      rl_row = rows.find { |r| r['team_id'] == rl_team.id }
      assert_equal License::SUSPENDED, rl_row['license_status_id'], 'Aufbau: die Lizenz ist gesperrt'
      assert_equal 'primary',   rl_row['license_type']
      assert_equal 'secondary', rows.find { |r| r['team_id'] == vl_team.id }['license_type']
    end

    # Die Uebersicht laesst eine fruehere Saison abfragen. Player#full_hash
    # schneidet die Lizenzen dabei an `Setting.current_min_team` ab, also an den
    # Mannschafts-IDs der LAUFENDEN Saison -- die Lizenzen der Vorsaison liegen
    # samt der abgefragten darunter. Die Wahl sieht dann keine einzige Lizenz
    # und darf daraus nicht schliessen, es gebe keine Hauptlizenz.
    test 'die Vorsaison-Ansicht unterscheidet Haupt- und Zusatzlizenz weiterhin' do
      rl_league = create(:league, game_operation: @go1, season_id: '17', league_class_id: 'rl')
      rl_team   = create(:team, league: rl_league, club: @club1)
      vl_league = create(:league, game_operation: @go1, season_id: '17', league_class_id: 'vl')
      vl_team   = create(:team, league: vl_league, club: @club1)

      create(:player, with_licenses: [
        { team: rl_team, status: License::APPROVED, season_id: '17' },
        { team: vl_team, status: License::APPROVED, season_id: '17' }
      ])
      # Wie auf Produktiv: Die laufende Saison 18 hat eine Schwelle, oberhalb
      # derer ihre Mannschaften liegen. Alles aus Saison 17 liegt darunter.
      create(:setting, current_season_id: '18', current_min_team: Team.maximum(:id) + 1)

      login_as(@admin)
      get '/api/v2/admin/licenses', params: { season_id: '17' }
      assert_response :success
      rows = JSON.parse(response.body)

      assert_equal 'primary',   rows.find { |r| r['team_id'] == rl_team.id }['license_type']
      assert_equal 'secondary', rows.find { |r| r['team_id'] == vl_team.id }['license_type']
    end

    # Der Umkehrschluss zum abgelehnten Antrag: Ist er die einzige Lizenz des
    # Spielers, darf die Abkuerzung "eine Lizenz = Hauptlizenz" ihn nicht doch
    # noch dazu machen.
    test 'ein abgelehnter Antrag bleibt auch als einzige Lizenz ohne Etikett' do
      rl_league = create(:league, game_operation: @go1, season_id: '18', league_class_id: 'rl')
      rl_team   = create(:team, league: rl_league, club: @club1)
      create(:player, with_licenses: [{ team: rl_team, status: License::DENIED, season_id: '18' }])

      login_as(@admin)
      get '/api/v2/admin/licenses', params: { season_id: '18' }

      row = JSON.parse(response.body).find { |r| r['team_id'] == rl_team.id }
      refute_nil row, 'Aufbau: der abgelehnte Antrag steht in der Liste'
      assert_nil row['license_type']
    end

    # Eine zurueckgezogene Lizenz ist genauso wenig eine Spielberechtigung wie
    # ein abgelehnter Antrag; auf Produktion sind es sogar die haeufigeren.
    test 'eine zurueckgezogene Lizenz traegt kein Etikett' do
      rl_league = create(:league, game_operation: @go1, season_id: '18', league_class_id: 'rl')
      rl_team   = create(:team, league: rl_league, club: @club1)
      create(:player, with_licenses: [{ team: rl_team, status: License::WITHDRAWN, season_id: '18' }])

      login_as(@admin)
      get '/api/v2/admin/licenses', params: { season_id: '18' }

      row = JSON.parse(response.body).find { |r| r['team_id'] == rl_team.id }
      refute_nil row, 'Aufbau: die zurueckgezogene Lizenz steht in der Liste'
      assert_nil row['license_type']
    end

    # -------------------------------------------------------------------------
    # gf_role — manuelle Erst-/Zweitlizenz-Zuordnung (GF-Erwachsenenbereich)
    # -------------------------------------------------------------------------

    test 'gespeicherte gf_role wird ausgegeben, ohne Zuordnung nil' do
      gf_buli = create(:league, game_operation: @go1, season_id: '18', league_class_id: '1fbl', field_size: 'GF',
                                 league_modus: 'league')
      buli_team = create(:team, league: gf_buli, club: @club1)
      gf_rl = create(:league, game_operation: @go1, season_id: '18', league_class_id: 'rl', field_size: 'GF',
                               league_modus: 'league')
      rl_team = create(:team, league: gf_rl, club: @club1)

      create(:player, with_licenses: [
        { team: buli_team, status: License::APPROVED, season_id: '18', gf_role: 'zweitlizenz' },
        { team: rl_team,   status: License::APPROVED, season_id: '18', gf_role: 'erstlizenz' }
      ])

      login_as(@admin)
      get '/api/v2/admin/licenses', params: { season_id: '18' }
      assert_response :success
      rows = JSON.parse(response.body)

      buli_row = rows.find { |r| r['team_id'] == buli_team.id }
      rl_row   = rows.find { |r| r['team_id'] == rl_team.id }
      go1_row  = rows.find { |r| r['team_id'] == @team_go1.id }

      # Die Zuordnung ist manuell – sie folgt NICHT der Ligahöhe: hier ist die
      # niedrigere Liga (Wahl des Spielers) die Erstlizenz.
      assert_equal 'zweitlizenz', buli_row['gf_role']
      assert_equal 'erstlizenz',  rl_row['gf_role']
      assert_nil go1_row['gf_role'], 'ohne Zuordnung bleibt gf_role leer'
    end

    # Fund 28 (Staging-Test 28.12.2026): Die Begründung einer Ausnahme war nirgends sichtbar.
    test 'Begründung einer Ausnahme steht an der Zeile, ohne Ausnahme nil' do
      license = @player_go1.licenses.first
      license['gf_exception'] = { 'reason' => 'Dritte Lizenz geduldet', 'created_by' => @admin.id,
                                  'created_at' => Time.current.iso8601, 'until_season_id' => '18' }
      @player_go1.update_column(:licenses, [license])

      login_as(@admin)
      get '/api/v2/admin/licenses', params: { season_id: '18' }
      assert_response :success
      rows = JSON.parse(response.body)

      assert_equal 'Dritte Lizenz geduldet', rows.find { |r| r['team_id'] == @team_go1.id }['gf_exception_reason']
      assert_nil rows.find { |r| r['team_id'] == @team_go2.id }['gf_exception_reason']
    end

    # -------------------------------------------------------------------------
    # Dokumente: saisonübergreifend am Spieler, per_season, Altersauflösung
    # -------------------------------------------------------------------------

    def attach_pdf(doc)
      doc.file.attach(io: StringIO.new('%PDF-1.4'), filename: 'doc.pdf', content_type: 'application/pdf')
      doc.save!
      doc
    end

    test 'einmaliges Dokument aus dem Altbestand (mit license_id) erfüllt auch die aktuelle Lizenz' do
      DocumentType.create!(name: 'Unterstellungserklärung', key: 'use')
      @league_go1.update!(required_documents: ['use'])
      attach_pdf(LicenseDocument.new(player: @player_go1, license_id: 'alte-lizenz-uuid', document_type: 'use'))

      login_as(@admin)
      get '/api/v2/admin/licenses'
      row = JSON.parse(response.body).find { |r| r['player_id'] == @player_go1.id }
      assert_includes row['required_documents'], 'use'
      assert row['documents']['use'], 'Altbestand-Dokument muss saisonübergreifend zählen'
      assert row['documents']['use_url'].present?
    end

    # Die Genehmigungsübersicht soll erkennbar machen, was seit dem letzten
    # Durchgang neu hochgeladen wurde. Dafür reist der Uploadzeitpunkt neben der
    # URL mit.
    test 'documents-Map führt den Uploadzeitpunkt je Dokumentart' do
      DocumentType.create!(name: 'Unterstellungserklärung', key: 'use')
      @league_go1.update!(required_documents: ['use'])
      doc = attach_pdf(LicenseDocument.new(player: @player_go1, document_type: 'use'))
      doc.update_columns(created_at: Time.zone.parse('2026-08-12 09:30:00'))

      login_as(@admin)
      get '/api/v2/admin/licenses'
      row = JSON.parse(response.body).find { |r| r['player_id'] == @player_go1.id }
      assert_equal Time.zone.parse('2026-08-12 09:30:00'),
                   Time.zone.parse(row['documents']['use_uploaded_at']),
                   'Uploadzeitpunkt muss dem created_at des Dokuments entsprechen'
    end

    # Kein Datum ohne abrufbares Dokument – sonst wiese die Übersicht einen
    # Upload aus, den dort niemand öffnen kann.
    test 'documents-Map lässt den Uploadzeitpunkt ohne Dokument leer' do
      DocumentType.create!(name: 'Unterstellungserklärung', key: 'use')
      @league_go1.update!(required_documents: ['use'])

      login_as(@admin)
      get '/api/v2/admin/licenses'
      row = JSON.parse(response.body).find { |r| r['player_id'] == @player_go1.id }
      assert row['documents'].key?('use_uploaded_at'), 'Frontend-Kontrakt: Key immer vorhanden'
      assert_nil row['documents']['use_uploaded_at']
    end

    # Ein erneuter Upload ersetzt den Datensatz, das Datum muss mitwandern –
    # sonst bliebe ein nachgereichtes Dokument in der Übersicht „alt".
    test 'erneuter Upload setzt den Uploadzeitpunkt neu' do
      DocumentType.create!(name: 'Unterstellungserklärung', key: 'use')
      @league_go1.update!(required_documents: ['use'])
      old = attach_pdf(LicenseDocument.new(player: @player_go1, document_type: 'use'))
      old.update_columns(created_at: Time.zone.parse('2026-06-01 08:00:00'))

      login_as(@admin)
      get '/api/v2/admin/licenses'
      row = JSON.parse(response.body).find { |r| r['player_id'] == @player_go1.id }
      assert_equal Time.zone.parse('2026-06-01 08:00:00'),
                   Time.zone.parse(row['documents']['use_uploaded_at'])

      old.destroy!
      neu = attach_pdf(LicenseDocument.new(player: @player_go1, document_type: 'use'))
      neu.update_columns(created_at: Time.zone.parse('2026-08-20 14:00:00'))

      get '/api/v2/admin/licenses'
      row = JSON.parse(response.body).find { |r| r['player_id'] == @player_go1.id }
      # Exakter Vergleich statt "irgendwann spaeter": Sonst haelt die Zusicherung
      # auch, wenn statt created_at des Dokuments ein beliebiger aktueller
      # Zeitstempel geliefert wuerde, etwa der des Anhangs.
      assert_equal Time.zone.parse('2026-08-20 14:00:00'),
                   Time.zone.parse(row['documents']['use_uploaded_at']),
                   'Nach dem Ersetzen muss der neue Uploadzeitpunkt gelten'
    end

    # Ein Dokument ohne abrufbare Datei (verlorener Blob) darf kein Datum
    # ausweisen -- sonst steht in der Uebersicht ein Upload, den dort niemand
    # oeffnen kann.
    test 'Dokument ohne Anhang liefert weder URL noch Uploadzeitpunkt' do
      DocumentType.create!(name: 'Unterstellungserklärung', key: 'use')
      @league_go1.update!(required_documents: ['use'])
      doc = attach_pdf(LicenseDocument.new(player: @player_go1, document_type: 'use'))
      doc.file.purge

      login_as(@admin)
      get '/api/v2/admin/licenses'
      row = JSON.parse(response.body).find { |r| r['player_id'] == @player_go1.id }
      assert row['documents']['use'], 'der Datensatz besteht weiter'
      assert_nil row['documents']['use_url']
      assert_nil row['documents']['use_uploaded_at']
    end

    # Eine archivierte Fassung ist kein aktueller Nachweis: abgeloest oder
    # geloescht, nur zur Belegbarkeit aufbewahrt. Ohne den Filter meldete die
    # Genehmigungsuebersicht ein geloeschtes Dokument weiter als vorhanden.
    test 'archivierte Fassung zaehlt in der Genehmigungsuebersicht nicht als vorhanden' do
      DocumentType.create!(name: 'Unterstellungserklärung', key: 'use')
      @league_go1.update!(required_documents: ['use'])
      doc = attach_pdf(LicenseDocument.new(player: @player_go1, document_type: 'use'))
      doc.archive!(reason: 'deleted')

      login_as(@admin)
      get '/api/v2/admin/licenses'
      row = JSON.parse(response.body).find { |r| r['player_id'] == @player_go1.id }
      assert_not row['documents']['use'], 'archivierte Fassung darf nicht als Nachweis zaehlen'
      assert_nil row['documents']['use_url']
      assert_nil row['documents']['use_uploaded_at']
    end

    # Zweiter Aufrufer von document_map_for: die Liga-Detailansicht der SBK
    # (players#admin_licenses). Sie speist im Frontend auch den
    # Genehmigungsdialog und war bisher ganz ohne Test -- die documents-Map
    # haengt dort unter team_license, nicht auf der obersten Ebene.
    test 'Liga-Detailansicht liefert den Uploadzeitpunkt unter team_license' do
      DocumentType.create!(name: 'Unterstellungserklärung', key: 'use')
      @league_go1.update!(required_documents: ['use'])
      doc = attach_pdf(LicenseDocument.new(player: @player_go1, document_type: 'use'))
      doc.update_columns(created_at: Time.zone.parse('2026-08-12 09:30:00'))

      login_as(@admin)
      get "/api/v2/admin/leagues/#{@league_go1.id}/licenses"
      assert_response :success

      players = JSON.parse(response.body).flat_map { |t| t['players'] || [] }
      entry = players.find { |pl| pl['id'] == @player_go1.id }
      assert entry, 'Spieler muss in der Liga-Detailansicht auftauchen'
      documents = entry.dig('team_license', 'documents')
      assert documents, 'team_license.documents muss gefuellt sein'
      assert_equal Time.zone.parse('2026-08-12 09:30:00'),
                   Time.zone.parse(documents['use_uploaded_at'])
    end

    test 'per_season-Dokument aus der Vorsaison zählt nicht für die aktuelle Lizenz' do
      DocumentType.create!(name: 'Sportärztliches Attest', key: 'attest', validity: 'per_season')
      @league_go1.update!(required_documents: ['attest'])
      old_doc = attach_pdf(LicenseDocument.new(player: @player_go1, document_type: 'attest', season_id: 17))

      login_as(@admin)
      get '/api/v2/admin/licenses'
      row = JSON.parse(response.body).find { |r| r['player_id'] == @player_go1.id }
      assert_not row['documents']['attest'], 'Vorsaison-Attest darf die Saison-18-Lizenz nicht erfüllen'
      assert_nil row['documents']['attest_uploaded_at'],
                 'ein Datum aus der Vorsaison saehe an dieser Lizenz plausibel aus und waere falsch'

      old_doc.destroy!
      attach_pdf(LicenseDocument.new(player: @player_go1, document_type: 'attest', season_id: 18))
      get '/api/v2/admin/licenses'
      row = JSON.parse(response.body).find { |r| r['player_id'] == @player_go1.id }
      assert row['documents']['attest'], 'Attest der laufenden Saison muss zählen'
    end

    test 'Volljährige: parental_consent entfällt aus required_documents, bleibt aber in der documents-Map' do
      DocumentType.create!(name: 'Zustimmung der Erziehungsberechtigten', key: 'parental_consent',
                           required_below_age: 18)
      @league_go1.update!(required_documents: ['parental_consent'])

      login_as(@admin)
      get '/api/v2/admin/licenses'
      row = JSON.parse(response.body).find { |r| r['player_id'] == @player_go1.id }
      assert_not_includes row['required_documents'], 'parental_consent',
                          'Spieler Jahrgang 1990 ist volljährig – Zustimmung nicht erforderlich'
      assert row['documents'].key?('parental_consent'), 'Frontend-Kontrakt: Key immer vorhanden'
    end

    # Bis 1.81.0 markierten die Lizenzansichten die Zustimmung bundesweit bei
    # jeder minderjährigen Person als fehlend, auch in Ligen, die sie gar nicht
    # verlangen. Maßgeblich ist jetzt allein die Liga.
    test 'Elternzustimmung erst mit dem Liga-Flag gefordert' do
      DocumentType.create!(name: 'Zustimmung der Erziehungsberechtigten', key: 'parental_consent',
                           required_below_age: 18)
      minor = create(:player, birthdate: 15.years.ago.to_date.to_s,
                              with_licenses: [{ team: @team_go1, status: License::REQUESTED, season_id: '18' }])

      login_as(@admin)
      get '/api/v2/admin/licenses'
      row = JSON.parse(response.body).find { |r| r['player_id'] == minor.id }
      assert_not_includes row['required_documents'], 'parental_consent',
                          'Ohne Liga-Flag verlangt die Liga keine Zustimmung'

      @league_go1.update!(parental_consent_required: true)
      get '/api/v2/admin/licenses'
      row = JSON.parse(response.body).find { |r| r['player_id'] == minor.id }
      assert_includes row['required_documents'], 'parental_consent',
                      'Mit Liga-Flag ist die Zustimmung für Minderjährige Pflicht'
      assert_not row['documents']['parental_consent'], 'ohne Upload weiterhin offen'
    end

    test 'Liga-Flag macht die Zustimmung nicht für Volljährige erforderlich' do
      DocumentType.create!(name: 'Zustimmung der Erziehungsberechtigten', key: 'parental_consent',
                           required_below_age: 18)
      @league_go1.update!(parental_consent_required: true)

      login_as(@admin)
      get '/api/v2/admin/licenses'
      row = JSON.parse(response.body).find { |r| r['player_id'] == @player_go1.id }
      assert_not_includes row['required_documents'], 'parental_consent'
    end

    # Die Kosten dieser Liste hingen an der Zahl der Ligen, nicht an der Zahl der
    # Lizenzen: je Liga eine eigene Spieler-Abfrage – und das ist ein Sequential
    # Scan über die ganze players-Tabelle, weil die Lizenzen in einer JSONB-Spalte
    # ohne passenden Index liegen – und das Ganze zweimal, weil league.licenses
    # erst für die Spieler-IDs und dann für die Antwort lief. Ligen ohne eine
    # einzige Lizenz kosteten dabei genauso viel wie volle.
    def sql_counts_for_index
      counts = Hash.new(0)
      subscriber = ActiveSupport::Notifications.subscribe('sql.active_record') do |_n, _s, _f, _i, payload|
        sql = payload[:sql]
        next if payload[:name] == 'SCHEMA' || sql.start_with?('BEGIN', 'COMMIT', 'ROLLBACK')

        counts[:total]   += 1
        counts[:players] += 1 if sql.include?('FROM "players"')
        counts[:teams]   += 1 if sql.include?('FROM "teams"')
      end
      get '/api/v2/admin/licenses'
      assert_response :success
      counts
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end

    # Die Verbandsuebersicht bietet einen Statusfilter "abgelehnt" und
    # "zurueckgezogen" sowie den Knopf "Ablehnung widerrufen" an. Beides lief
    # ins Leere, weil die Liste nur erteilte und beantragte Lizenzen lieferte:
    # Ein abgelehnter Antrag war fuer den Verband nur noch ueber die
    # Lizenzliste der Mannschaft erreichbar, die er nicht im Menue hat.
    # --- Lizenzanzahl je Spieler und Saison (#713) -------------------------
    #
    # Landesverbaende genehmigen je Spieler hoechstens sechs oder acht
    # Lizenzen. Die Zahl an der Zeile erspart das Durchzaehlen.

    test 'die Zeile nennt erteilte und offen beantragte Lizenzen der Saison' do
      zweite_liga  = create(:league, game_operation: @go1, season_id: '18')
      zweites_team = create(:team, league: zweite_liga, club: @club1)
      dritte_liga  = create(:league, game_operation: @go1, season_id: '18')
      drittes_team = create(:team, league: dritte_liga, club: @club1)

      spieler = create(:player, with_licenses: [
        { team: @team_go1, status: License::APPROVED, season_id: '18' },
        { team: zweites_team, status: License::REQUESTED, season_id: '18' },
        { team: drittes_team, status: License::DENIED,    season_id: '18' },
        { team: @team_prev, status: License::APPROVED, season_id: '17' }
      ])

      login_as(@admin)
      get '/api/v2/admin/licenses'
      assert_response :success

      zeilen = JSON.parse(response.body).select { |r| r['player_id'] == spieler.id }
      assert_equal 3, zeilen.size

      # Die Vorsaison zaehlt nicht mit, der abgelehnte Antrag auch nicht --
      # erteilt wurde da nie etwas und offen ist er ebenfalls nicht mehr.
      assert_equal [1], zeilen.map { |r| r['licenses_approved_season'] }.uniq
      assert_equal [1], zeilen.map { |r| r['licenses_requested_season'] }.uniq
    end

    test 'die Zahl zaehlt ueber alle Verbaende, nicht nur ueber die sichtbaren Ligen' do
      spieler = create(:player, with_licenses: [
        { team: @team_go1, status: License::APPROVED, season_id: '18' },
        { team: @team_go2, status: License::APPROVED, season_id: '18' }
      ])

      # Der SBK sieht nur die Zeile seines eigenen Verbandes. Die Lizenz im
      # anderen Verband zaehlt trotzdem auf dieselbe Obergrenze ein, sonst
      # genehmigte er die siebte im Glauben, es sei die zweite.
      login_as(@sbk)
      get '/api/v2/admin/licenses'
      assert_response :success

      zeilen = JSON.parse(response.body).select { |r| r['player_id'] == spieler.id }
      assert_equal 1, zeilen.size
      assert_equal @go2.id, zeilen.first['game_operation_id']
      assert_equal 2, zeilen.first['licenses_approved_season']
    end

    test 'eine spaeter entwertete Lizenz zaehlt weiter mit' do
      spieler = create(:player, with_licenses: [
        { team: @team_go1, status: License::APPROVED, season_id: '18' },
        { team: @team_go2, status: License::APPROVED, season_id: '18' }
      ])
      # Die zweite Lizenz ist durch einen Transfer ungueltig geworden. Sie
      # war aber erteilt und hat eine Gebuehr ausgeloest, fuer die Obergrenze
      # zaehlt sie also weiter.
      lizenzen = spieler.licenses.deep_dup
      lizenzen.last['history'] << { 'license_status_id' => License::TRANSFER,
                                    'created_at' => Time.zone.now.iso8601 }
      spieler.update!(licenses: lizenzen)

      login_as(@admin)
      get '/api/v2/admin/licenses'
      assert_response :success

      zeilen = JSON.parse(response.body).select { |r| r['player_id'] == spieler.id }
      assert_equal 2, zeilen.size, 'die transferungueltige Lizenz steht mit eigener Zeile in der Liste (#787)'
      assert_equal [License::APPROVED, License::TRANSFER], zeilen.map { |r| r['license_status_id'] }.sort
      assert_equal [2], zeilen.map { |r| r['licenses_approved_season'] }.uniq
      assert_equal [0], zeilen.map { |r| r['licenses_requested_season'] }.uniq
    end

    test 'eine auf beantragt zurueckgesetzte Lizenz zaehlt nur einmal' do
      spieler = create(:player, with_licenses: [
        { team: @team_go1, status: License::APPROVED, season_id: '18' }
      ])
      lizenzen = spieler.licenses.deep_dup
      lizenzen.first['history'] << { 'license_status_id' => License::REQUESTED,
                                     'created_at' => Time.zone.now.iso8601 }
      spieler.update!(licenses: lizenzen)

      login_as(@admin)
      get '/api/v2/admin/licenses'
      assert_response :success

      zeile = JSON.parse(response.body).find { |r| r['player_id'] == spieler.id }
      # Erteilt war sie, also steht sie dort -- und nicht zusaetzlich unter den
      # offenen Antraegen. Eine Lizenz, zwei Zahlen: sie darf nur in eine.
      assert_equal 1, zeile['licenses_approved_season']
      assert_equal 0, zeile['licenses_requested_season']
    end

    test 'die Zahl folgt der abgefragten Saison' do
      # Zwei Saisons am selben Profil, sonst kaeme dieselbe 1 auch heraus,
      # wenn die Saisonbedingung ganz fehlte.
      spieler = create(:player, with_licenses: [
        { team: @team_go1, status: License::APPROVED, season_id: '18' },
        { team: @team_prev, status: License::APPROVED, season_id: '17' }
      ])

      login_as(@admin)
      get '/api/v2/admin/licenses', params: { season_id: '17' }
      assert_response :success

      zeile = JSON.parse(response.body).find { |r| r['player_id'] == spieler.id }
      assert_equal 1, zeile['licenses_approved_season']
      assert_equal 0, zeile['licenses_requested_season']
    end

    # Der Bestand fuehrt die Saison ueberwiegend NICHT an der Lizenz: Messung
    # auf Produktion am 21.09.2026 -- in der laufenden Saison tragen alle 8.414
    # gelisteten Lizenzen eine `season_id`, in jeder frueheren keine einzige.
    # Die Zeile entsteht trotzdem, weil die Mannschaft die Saison haelt. Ohne
    # denselben Rueckgriff in der Zaehlung stuende in der Vorsaison-Ansicht
    # durchgehend eine 0 neben den Zeilen.
    test 'eine Lizenz ohne eigene Saisonangabe zaehlt ueber ihre Mannschaft' do
      spieler = create(:player, with_licenses: [
        { team: @team_go1, status: License::APPROVED, season_id: nil }
      ])

      login_as(@admin)
      get '/api/v2/admin/licenses'
      assert_response :success

      zeilen = JSON.parse(response.body).select { |r| r['player_id'] == spieler.id }
      assert_equal 1, zeilen.size, 'die Zeile entsteht ueber die Mannschaft'
      assert_equal 1, zeilen.first['licenses_approved_season'],
                   'die Zeile darf ihre eigene Lizenz nicht uebersehen'
    end

    test 'eine Lizenz ohne Saisonangabe zaehlt nur in der Saison ihrer Mannschaft' do
      spieler = create(:player, with_licenses: [
        { team: @team_prev, status: License::APPROVED, season_id: nil }
      ])

      login_as(@admin)
      get '/api/v2/admin/licenses', params: { season_id: '17' }
      assert_response :success
      zeile = JSON.parse(response.body).find { |r| r['player_id'] == spieler.id }
      assert_equal 1, zeile['licenses_approved_season']

      # In der laufenden Saison taucht dasselbe Profil nicht auf, die Lizenz
      # der Vorsaison darf dort auch nicht mitzaehlen.
      get '/api/v2/admin/licenses', params: { season_id: '18' }
      assert_response :success
      assert_nil(JSON.parse(response.body).find { |r| r['player_id'] == spieler.id })
    end

    # Die Factory schreibt genau einen History-Eintrag. Eine so angelegte
    # zurueckgezogene Lizenz war nie erteilt -- der reale Weg ist
    # erteilt -> zurueckgezogen bzw. erteilt -> geloescht, und nur der belegt
    # die Fachregel "die Gebuehr ist entstanden".
    test 'zurueckgezogene und geloeschte Lizenzen zaehlen weiter als erteilt' do
      zweite_liga = create(:league, game_operation: @go1, season_id: '18')
      zweites_team = create(:team, league: zweite_liga, club: @club1)
      spieler = create(:player, with_licenses: [
        { team: @team_go1, status: License::APPROVED, season_id: '18' },
        { team: zweites_team, status: License::APPROVED, season_id: '18' },
        { team: @team_go2, status: License::APPROVED, season_id: '18' }
      ])

      lizenzen = spieler.licenses.deep_dup
      lizenzen[1]['history'] << { 'license_status_id' => License::WITHDRAWN,
                                  'created_at' => Time.zone.now.iso8601 }
      lizenzen[2]['history'] << { 'license_status_id' => License::DELETED,
                                  'created_at' => Time.zone.now.iso8601 }
      spieler.update!(licenses: lizenzen)

      login_as(@admin)
      get '/api/v2/admin/licenses'
      assert_response :success

      zeile = JSON.parse(response.body).find { |r| r['player_id'] == spieler.id }
      assert_equal 3, zeile['licenses_approved_season']
      assert_equal 0, zeile['licenses_requested_season']
    end

    # Die Sperre ist der Grund, warum die Zaehlung die History liest statt den
    # heutigen Status: Sie legt sich als juengster Eintrag ueber beides.
    test 'eine Sperre aendert an beiden Zahlen nichts' do
      zweite_liga = create(:league, game_operation: @go1, season_id: '18')
      zweites_team = create(:team, league: zweite_liga, club: @club1)
      spieler = create(:player, with_licenses: [
        { team: @team_go1, status: License::APPROVED, season_id: '18' },
        { team: zweites_team, status: License::REQUESTED, season_id: '18' }
      ])

      lizenzen = spieler.licenses.deep_dup
      lizenzen.each do |lizenz|
        lizenz['history'] << { 'license_status_id' => License::SUSPENDED,
                               'created_at' => Time.zone.now.iso8601 }
      end
      spieler.update!(licenses: lizenzen)

      login_as(@admin)
      get '/api/v2/admin/licenses'
      assert_response :success

      zeile = JSON.parse(response.body).find { |r| r['player_id'] == spieler.id }
      assert_equal 1, zeile['licenses_approved_season']
      assert_equal 1, zeile['licenses_requested_season'],
                   'die gesperrte Antragslizenz bleibt ein offener Antrag'
    end

    # Ueber cup_leagues erzeugt EINE Lizenz zwei Zeilen. Gezaehlt werden
    # Lizenzen, nicht Zeilen -- genau der Fehler, den das Durchzaehlen von Hand
    # machte.
    test 'eine Lizenz mit zwei Zeilen zaehlt trotzdem einmal' do
      pokal = create(:league, game_operation: @go1, season_id: '18', league_type: 'cup')
      @team_go1.update!(cup_leagues: [pokal.id])
      spieler = create(:player, with_licenses: [
        { team: @team_go1, status: License::APPROVED, season_id: '18' }
      ])

      login_as(@admin)
      get '/api/v2/admin/licenses'
      assert_response :success

      zeilen = JSON.parse(response.body).select { |r| r['player_id'] == spieler.id }
      assert_equal 2, zeilen.size, 'Liga und Pokal ergeben zwei Zeilen'
      assert_equal [1], zeilen.map { |r| r['licenses_approved_season'] }.uniq
    end

    test 'abgelehnte und zurückgezogene Lizenzen stehen in der Verbandsübersicht' do
      denied = create(:player, with_licenses: [{ team: @team_go1, status: License::DENIED, season_id: '18' }])
      withdrawn = create(:player, with_licenses: [{ team: @team_go1, status: License::WITHDRAWN, season_id: '18' }])

      login_as(@admin)
      get '/api/v2/admin/licenses'
      assert_response :success
      body = JSON.parse(response.body)

      denied_row = body.find { |r| r['player_id'] == denied.id }
      assert denied_row, 'ohne die Zeile hat der Widerruf-Knopf nichts, woran er haengen kann'
      assert_equal License::DENIED, denied_row['license_status_id']
      assert_equal 'abgelehnt', denied_row['license_status']

      withdrawn_row = body.find { |r| r['player_id'] == withdrawn.id }
      assert withdrawn_row, 'der Statusfilter bietet "zurueckgezogen" an'
      assert_equal License::WITHDRAWN, withdrawn_row['license_status_id']
    end

    # Wenn jede beantragte Lizenz Geld kostet, muss die Uebersicht auch die
    # spaeter ungueltigen zeigen (#787).
    test 'gelöschte, transferungültige und ignorierte Lizenzen stehen in der Verbandsübersicht' do
      deleted = create(:player, with_licenses: [{ team: @team_go1, status: License::DELETED, season_id: '18' }])
      transfer = create(:player, with_licenses: [{ team: @team_go1, status: License::TRANSFER, season_id: '18' }])
      ignored = create(:player, with_licenses: [{ team: @team_go1, status: License::IGNORED, season_id: '18' }])

      login_as(@admin)
      get '/api/v2/admin/licenses'
      body = JSON.parse(response.body)

      { deleted => License::DELETED, transfer => License::TRANSFER, ignored => License::IGNORED }.each do |player, status|
        row = body.find { |r| r['player_id'] == player.id }
        assert row, "Lizenz mit Status #{status} fehlt"
        assert_equal status, row['license_status_id']
        assert_equal License::NAMES[status], row['license_status']
        assert_nil row['license_type'], 'eine ungueltige Lizenz nimmt an der Hauptlizenz-Wahl nicht teil'
      end
    end

    # Die Status-ID liegt in der JSONB-History nicht typgarantiert vor.
    test 'eine gelöschte Lizenz mit Status-ID als Zeichenkette steht in der Verbandsübersicht' do
      spieler = create(:player, with_licenses: [{ team: @team_go1, status: License::APPROVED, season_id: '18' }])
      lizenzen = spieler.licenses.deep_dup
      lizenzen.first['history'] << { 'license_status_id' => '4', 'created_at' => Time.zone.now.iso8601 }
      spieler.update!(licenses: lizenzen)

      login_as(@admin)
      get '/api/v2/admin/licenses'

      row = JSON.parse(response.body).find { |r| r['player_id'] == spieler.id }
      assert row, 'die geloeschte Lizenz fehlt'
      assert_equal License::DELETED, row['license_status_id'].to_i
      assert_equal License::NAMES[License::DELETED], row['license_status']
    end

    # Neben einer neueren erteilten Lizenz blieb die geloeschte unsichtbar,
    # weil Player#license_for_team nur eine Lizenz je Mannschaft liefert.
    test 'mehrere Lizenzen desselben Spielers bei derselben Mannschaft stehen je in einer Zeile' do
      spieler = create(:player, with_licenses: [
        { team: @team_go1, status: License::DELETED, season_id: '18', created_at: 3.days.ago.iso8601 },
        { team: @team_go1, status: License::APPROVED, season_id: '18', created_at: 2.days.ago.iso8601 }
      ])

      login_as(@admin)
      get '/api/v2/admin/licenses'

      zeilen = JSON.parse(response.body).select { |r| r['player_id'] == spieler.id }
      assert_equal 2, zeilen.size
      assert_equal [License::APPROVED, License::DELETED], zeilen.map { |r| r['license_status_id'] },
                   'die aktive Lizenz steht vorn'
      assert_equal spieler.licenses.map { |l| l['id'] }.sort, zeilen.map { |r| r['license_id'] }.sort
      assert_equal %w[primary], zeilen.map { |r| r['license_type'] }.compact
      assert_equal [1], zeilen.map { |r| r['licenses_approved_season'] }.uniq,
                   'die geloeschte, nie erteilte Lizenz zaehlt nicht als erteilt'
    end

    test 'die Zeile nennt Grund, Zeitpunkt und Person der letzten Statusänderung' do
      sbk_user = create(:user, :admin, first_name: 'Erika', last_name: 'Muster')
      spieler = create(:player, with_licenses: [{ team: @team_go1, status: License::APPROVED, season_id: '18' }])
      lic = spieler.licenses.first
      lic['history'] << { 'license_status_id' => License::DELETED, 'reason' => 'Doppelt beantragt',
                          'created_by' => sbk_user.id, 'created_at' => 1.hour.ago.iso8601 }
      spieler.save!(validate: false)

      login_as(@admin)
      get '/api/v2/admin/licenses'

      row = JSON.parse(response.body).find { |r| r['player_id'] == spieler.id }
      assert_equal License::DELETED, row['license_status_id']
      assert_equal 'Doppelt beantragt', row['status_reason']
      assert_equal sbk_user.id, row['status_changed_by_id']
      assert_equal 'Erika Muster', row['status_changed_by_name']
      assert row['status_changed_at'].present?
    end

    # Die Kaderliste einer Liga ist die Gegenprobe: Dort ist ein abgelehnter
    # Antrag kein Teil der Mannschaft, und die Ausweitung darf nicht
    # durchschlagen.
    test 'die Liga-Detailansicht zeigt abgelehnte Lizenzen weiterhin nicht' do
      denied = create(:player, with_licenses: [{ team: @team_go1, status: License::DENIED, season_id: '18' }])
      deleted = create(:player, with_licenses: [{ team: @team_go1, status: License::DELETED, season_id: '18' }])
      doppelt = create(:player, with_licenses: [
        { team: @team_go1, status: License::DELETED, season_id: '18' },
        { team: @team_go1, status: License::APPROVED, season_id: '18' }
      ])

      login_as(@admin)
      get "/api/v2/admin/leagues/#{@league_go1.id}/licenses"
      assert_response :success

      player_ids = JSON.parse(response.body).flat_map { |t| (t['players'] || []).map { |pl| pl['id'] } }
      assert_includes     player_ids, @player_go1.id, 'die erteilte Lizenz steht weiter im Kader'
      assert_not_includes player_ids, denied.id
      assert_not_includes player_ids, deleted.id
      assert_equal 1, player_ids.count(doppelt.id), 'im Kader steht der Spieler einmal, nicht je Lizenz'
    end

    # Die Hoechstzahl je Mannschaft prueft die API nicht; die SBK zaehlt anhand
    # dieser Markierung selbst.
    test 'Liga-Detailansicht markiert Overage-Spielerinnen' do
      @league_go1.update!(deadline: Date.new(2014, 1, 1), before_deadline: false, female_overage_years: 1)
      @player_go1.update!(birthdate: Date.new(2013, 6, 1), gender: 'W')
      regulaer = create(:player, birthdate: Date.new(2014, 6, 1), gender: 'W',
                                 with_licenses: [{ team: @team_go1, status: License::APPROVED, season_id: '18' }])

      login_as(@admin)
      get "/api/v2/admin/leagues/#{@league_go1.id}/licenses"
      assert_response :success

      players = JSON.parse(response.body).flat_map { |t| t['players'] || [] }
      assert players.find { |pl| pl['id'] == @player_go1.id }.dig('team_license', 'female_overage')
      assert_not players.find { |pl| pl['id'] == regulaer.id }.dig('team_license', 'female_overage')
    end

    # Die Sperre setzt die Spielberechtigung aus, und ein abgelehnter Antrag
    # hat keine. Ohne diese Grenze traege die Zeile den Status "gesperrt"
    # statt "abgelehnt", sobald der Spieler irgendwo gesperrt ist -- und der
    # Widerruf-Knopf haengt am Status.
    test 'eine Sperre färbt einen abgelehnten Antrag nicht auf gesperrt' do
      denied = create(:player, with_licenses: [{ team: @team_go1, status: License::DENIED, season_id: '18' }])
      PlayerSuspension.create!(player: denied, team_id: @team_go1.id,
                               valid_from: 1.day.ago.to_date, valid_until: 1.month.from_now.to_date)

      login_as(@admin)
      get '/api/v2/admin/licenses'

      row = JSON.parse(response.body).find { |r| r['player_id'] == denied.id }
      assert row, 'die abgelehnte Lizenz steht in der Liste'
      assert_equal License::DENIED, row['license_status_id']
      assert_equal License::DENIED, row['base_status_id']
    end

    test 'Abfragezahl der Liste wächst nicht mit der Zahl der Ligen' do
      login_as(@admin)
      baseline = sql_counts_for_index

      # Zehn weitere Ligen derselben Saison, alle ohne jede Lizenz.
      10.times do
        league = create(:league, game_operation: @go1, season_id: '18')
        create(:team, league: league, club: @club1)
      end

      grown = sql_counts_for_index

      assert_equal 1, baseline[:players],
                   'die Spieler aller Ligen werden in einer Abfrage geladen'
      assert_equal baseline[:players], grown[:players],
                   'zehn zusätzliche Ligen dürfen keine weitere Spieler-Abfrage kosten'
      assert_equal baseline[:teams], grown[:teams],
                   'auch die Teams werden gebündelt geladen'
      assert_operator grown[:total], :<=, baseline[:total] + 2,
                      'die Gesamtzahl der Abfragen darf mit den Ligen nicht mitwachsen ' \
                      "(#{baseline[:total]} → #{grown[:total]})"
    end
  end
end
