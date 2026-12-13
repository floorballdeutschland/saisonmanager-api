module Admin
  class RefereeAssignmentsController < ApplicationController
    include RefereeScoping

    before_action :authenticate_user
    # Zwei Ansichten hinter einem Menüpunkt (#403): die personenscharfe Ansetzung
    # (Weg 2, Ansetzer-Rolle) und der reduzierte Modus (Weg 3, RSK pflegt Verein
    # oder Freitext). Der Zugang wird deshalb zweistufig geprüft – erst überhaupt,
    # dann je Aktion, damit die RSK nicht in den Personen-Weg greifen kann.
    before_action :authorize_assignment_access!
    before_action :authorize_person_level!, only: %i[create update notify publish
                                                     available available_coaches availability
                                                     update_notes]
    before_action :authorize_club_level!, only: %i[league_clubs update_club_assignment
                                                   club_coaches update_club_coach]

    # Welche Reihenfolge gilt, entscheidet die Rolle (club_level_view?), nicht ein
    # Parameter: die beiden Ansichten liegen hinter einem Menüpunkt.
    #
    # Der Personen-Weg arbeitet chronologisch, dort grenzen die Zeitraum-Reiter ein.
    # `game_days.date` ist eine Textspalte, sortiert also lexikografisch; bei
    # durchgängigem YYYY-MM-DD ist das dasselbe wie chronologisch.
    PERSON_LEVEL_GAMES_ORDER = 'game_days.date ASC, games.start_time ASC NULLS LAST'.freeze
    # Der reduzierte Modus wird Liga für Liga und darin Spieltag für Spieltag
    # abgearbeitet; eine rein chronologische Liste mischt die Ligen und zwingt
    # die RSK, zeilenweise zwischen ihnen zu springen. `game_days.number` ist
    # nullable und wird von keiner Validierung erzwungen (der Spielplan-Import
    # setzt sie immer, die Spieltags-Endpunkte nicht), deshalb NULLS LAST plus
    # Datum als Rückfallebene.
    #
    # Innerhalb des Spieltags dieselbe Reihenfolge wie im Spielplan: erst der
    # Anwurf, dann die Spielnummer als stabiler Gleichstand. `start_time` ist
    # Text, '' muss deshalb wie NULL ans Ende und nicht an den Anfang;
    # `game_number` ist ebenfalls Text und enthält in K.-o.-Runden „HF1“ oder
    # „FIN“, ein blanker ::integer-Cast bräche die ganze Abfrage ab.
    CLUB_LEVEL_GAMES_ORDER = <<~SQL.squish.freeze
      leagues.name ASC,
      game_days.number ASC NULLS LAST,
      game_days.date ASC,
      NULLIF(games.start_time, '') ASC NULLS LAST,
      CASE WHEN games.game_number ~ '^[0-9]+$' THEN games.game_number::integer END ASC NULLS LAST
    SQL

    # GET /api/v2/admin/referee_assignments
    def index
      scope = RefereeAssignment.includes(
        :referee1, :referee2, :coach, :club,
        game: { game_day: [:league, :arena, :club] }
      )

      # Serverseitiger LV-Scope: ein nicht-globaler Ansetzer sieht nur Ansetzungen
      # für Spiele in seinem game_operation-Scope (analog zu #games); im
      # reduzierten Modus gilt der RSK-Scope.
      go_ids = view_scope_go_ids
      if go_ids
        scoped_game_ids = Game.joins(game_day: :league)
                              .where(leagues: { game_operation_id: go_ids })
                              .select(:id)
        scope = scope.where(game_id: scoped_game_ids)
      end

      if params[:game_operation_id].present?
        scope = scope.joins(game: { game_day: :league })
                     .where(leagues: { game_operation_id: params[:game_operation_id] })
      end

      if params[:season_id].present?
        scope = scope.joins(game: { game_day: :league })
                     .where(leagues: { season_id: params[:season_id] })
      end

      if params[:date_from].present?
        scope = scope.joins(game: :game_day)
                     .where("TO_DATE(game_days.date, 'YYYY-MM-DD') >= ?", params[:date_from])
      end

      if params[:date_to].present?
        scope = scope.joins(game: :game_day)
                     .where("TO_DATE(game_days.date, 'YYYY-MM-DD') <= ?", params[:date_to])
      end

      assignments = scope.to_a
      officials = officiating_by_game(assignments)
      render json: assignments.map { |a| assignment_json(a, officials[a.game_id]) }
    end

    # GET /api/v2/admin/referee_assignments/games?season_id=X&date_from=Y&date_to=Z
    def games
      go_ids = view_scope_go_ids

      scope = Game.not_started.includes(
        :home_team, :guest_team, { referee_assignment: :coach },
        game_day: [{ league: { game_operation: :state_association } }, :arena, :club]
      ).joins(game_day: :league)

      scope = scope.where(leagues: { game_operation_id: go_ids }) if go_ids

      scope = scope.where(leagues: { season_id: params[:season_id] }) if params[:season_id].present?

      if params[:date_from].present?
        scope = scope.where("TO_DATE(game_days.date, 'YYYY-MM-DD') >= ?", params[:date_from])
      end
      if params[:date_to].present?
        scope = scope.where("TO_DATE(game_days.date, 'YYYY-MM-DD') <= ?", params[:date_to])
      end

      # Personen-Weg: nur Spiele, die für die Personenebene markiert sind
      # (person_level_assignment) oder für die bereits eine Ansetzung existiert.
      # Letzteres ist nötig, weil eine veröffentlichte Ansetzung das Spiel
      # sichtbar halten muss, auch wenn die Markierung nachträglich fällt.
      #
      # Bis August 2026 stand die Markierung als Sentinel-Text im
      # nominated_referee_string; die Migration hat sie in die Spalte überführt.
      #
      # Reduzierter Modus: kein Markierungsfilter. Die RSK pflegt jedes künftige
      # Spiel ihres Verbandsscopes; die für die Personenebene markierten sind dort
      # nicht ausgeblendet, sondern gesperrt (`locked` im Payload) – ausgeblendet
      # wüsste die RSK nicht, warum ein Spiel fehlt.
      unless club_level_view?
        scope = scope.where(
          'games.person_level_assignment = TRUE OR games.id IN (?)',
          RefereeAssignment.where.not(game_id: nil).select(:game_id)
        )
      end

      scope = scope.order(
        Arel.sql(club_level_view? ? CLUB_LEVEL_GAMES_ORDER : PERSON_LEVEL_GAMES_ORDER)
      )

      games = scope.to_a
      note_authors = note_author_names(games)
      # Spieldauer je Liga einmal: effective_game_duration_minutes liest im
      # Rückfall die globalen Einstellungen.
      durations = games.map { |g| g.game_day.league }.compact.uniq
                       .to_h { |l| [l.id, l.effective_game_duration_minutes] }
      same_day = club_level_view? ? {} : same_day_for_games(games)

      render json: games.map { |g|
        a = g.referee_assignment
        go = g.game_day.league&.game_operation
        {
          id: g.id,
          game_number: g.game_number,
          date: g.game_day.date,
          start_time: g.start_time,
          home_team: g.home_team&.name,
          guest_team: g.guest_team&.name,
          # Vereins-IDs der beiden Mannschaften → clientseitige Befangenheits-Warnung,
          # wenn ein angesetzter Schiri/Coach Mitglied eines dieser Vereine ist.
          home_team_club_id: g.home_team&.club_id,
          guest_team_club_id: g.guest_team&.club_id,
          league: g.game_day.league&.name,
          league_id: g.game_day.league_id,
          # Ligen verschiedener Verbände heißen oft gleich, und ein RSK-Scope
          # kann mehrere Spielbetriebe umfassen. Ohne den Verband wären zwei
          # gleichnamige Ligen in der Ligaauswahl nicht zu unterscheiden, und
          # die Spiele der zweiten blieben unbemerkt liegen.
          game_operation: go && (go.short_name.presence || go.name),
          # Spieltag als eigene Einheit: die Anzeige gruppiert danach. Über das
          # Datum allein ginge das nicht, denn zwei Spieltage derselben Liga
          # können auf denselben Tag fallen.
          game_day_id: g.game_day_id,
          game_day_number: g.game_day.number,
          # Markierung „personenscharf ansetzen". Im reduzierten Modus sperrt sie
          # die Zeile, im Personen-Weg ist sie die Eintrittskarte in die Liste.
          person_level_assignment: g.person_level_assignment,
          # Gesperrt ist auch ein Spiel mit bereits angesetztem Gespann – siehe
          # club_assignment_block_reason: veröffentlichte Ansetzungen aus der
          # Zeit des Sentinels tragen die Markierung nicht mehr.
          locked: club_level_view? && club_assignment_block_reason(g).present?,
          # Aktueller Freitext im Spielplan – im reduzierten Modus das
          # Eingabefeld, das die RSK pflegt.
          nominated_referee_string: g.nominated_referee_string,
          assignment_club_id: a&.club_id,
          # Reduzierter Modus mit Coach-Ansetzung (Schalter am Landesverband).
          # Je Spiel, weil ein RSK-Scope mehrere Verbände mit verschiedenem
          # Schalterstand umfassen kann.
          coach_assignable: club_level_view? && club_coach_assignment_allowed?(g),
          coach_id: a&.coach_id,
          coach_name: a&.coach && "#{a.coach.vorname} #{a.coach.nachname}",
          # Bundesspielbetrieb (national markiert) → für die clientseitige
          # Lizenz-Vorauswahl (FD-Spiele defaulten auf N-Lizenz).
          national: go.present? && go.national?,
          arena: g.game_day.arena&.name,
          # Halle und angenommene Spieldauer für die clientseitige Prüfung noch
          # nicht gespeicherter Mehrfachansetzungen (#1050), dieselbe Regel wie
          # in RefereeDayAssignments.
          arena_id: g.game_day.arena_id,
          duration_minutes: durations[g.game_day.league_id],
          # Andere Ansetzungen des Tages für die hier angesetzten Personen, je
          # Person. Die Kandidatenliste bringt dasselbe, lädt aber erst beim
          # Klick ins Feld; ohne diese Angabe sähe eine gespeicherte Ansetzung
          # einen später entstandenen Konflikt erst nach dem Klick.
          same_day_assignments: same_day[g.id] || {},
          arena_postcode: g.game_day.arena&.postcode,
          arena_city: g.game_day.arena&.city,
          club: g.game_day.club&.name,
          assignment_id: a&.id,
          assignment_status: a&.status,
          # Freitext-Spielinformationen für das Gespann (nur Ansetzung + Gespann).
          referee_notes: g.referee_notes,
          referee_notes_updated_at: g.referee_notes_updated_at&.iso8601,
          referee_notes_updated_by_name: note_authors[g.referee_notes_updated_by]
        }
      }
    end

    # GET /api/v2/admin/referee_assignments/clubs
    # Vereine, die als „angesetzter Verein" gewählt werden können: die Vereine
    # des eigenen Landesverbands (bzw. der via Freigabe geteilten LV), analog
    # zum Schiri-Bestands-Scope. Admins (kein Scope) erhalten alle Vereine.
    def clubs
      go_ids = assigner_scope_go_ids
      scope = go_ids ? Club.where(id: lv_club_ids(go_ids)) : Club.all
      render json: scope.order(:name).map { |c| { id: c.id, name: c.name } }
    end

    # GET /api/v2/admin/referee_assignments/league_clubs?league_id=X
    # Reduzierter Modus (Weg 3): die Vereine der Mannschaften *dieser Liga*. Ein
    # Gespann stellt in der Regel einer der beteiligten Vereine – die LV-weite
    # Liste aus #clubs wäre hier ein Heuhaufen.
    def league_clubs
      league = League.find_by(id: params[:league_id])
      return render json: { error: 'Liga nicht gefunden' }, status: :not_found unless league
      return unless authorize_club_game_operation!(league.game_operation_id)

      clubs = league_assignment_clubs(league)
      render json: clubs.sort_by { |c| c.name.to_s }.map { |c| { id: c.id, name: c.name } }
    end

    # PATCH /api/v2/admin/referee_assignments/games/:game_id/club_assignment
    # Reduzierter Modus (Weg 3): entweder einen Verein benennen, der das Gespann
    # stellt, oder Personen/Paare als Freitext eintragen. Beides landet sofort
    # öffentlich im Spielplan (nominated_referee_string) – ein Schritt
    # „Veröffentlichen" wie im Personen-Weg gibt es hier bewusst nicht.
    def update_club_assignment
      game = Game.includes(:referee_assignment, game_day: :league).find_by(id: params[:game_id])
      return render json: { error: 'Spiel nicht gefunden' }, status: :not_found unless game

      league = game.game_day&.league
      return unless authorize_club_game_operation!(league&.game_operation_id)

      reason = club_assignment_block_reason(game)
      return render json: { error: reason }, status: :unprocessable_entity if reason

      club_id = params[:club_id].presence
      free_text = params[:nominated_referee_string]

      if club_id.present?
        # Nur Vereine der Mannschaften dieser Liga. Ohne diese Prüfung ließe sich
        # per API ein beliebiger Verein eintragen – der Name stünde öffentlich im
        # Spielplan und die club_id ist der Anker für die spätere Selbstbenennung
        # durch den Verein.
        club = league_assignment_clubs(league).find { |c| c.id == club_id.to_i }
        return render json: { error: 'Verein nicht gefunden' }, status: :not_found unless club

        assign_club_to_game!(game, club)
      else
        # Freitext (oder Leeren) ersetzt eine zuvor gewählte Vereins-Ansetzung.
        # Der Datensatz muss weg, sonst hält ihn der Verlauf und die
        # Spieleliste (Filter „… ODER hat Ansetzung") als Geist weiter fest.
        # Ausnahme: Hängt ein Coach daran, bleibt der Datensatz und verliert
        # nur den Verein. Sonst würfe ein Freitext den angesetzten (und
        # benachrichtigten) Coach kommentarlos aus dem Spiel.
        # Zusammen in einer Transaktion: sonst bliebe die Ansetzung gelöscht,
        # wenn das Schreiben des Freitextes scheitert.
        ActiveRecord::Base.transaction do
          assignment = game.referee_assignment
          if assignment&.coach_id.present?
            assignment.update!(club_id: nil, updated_by: current_user.id)
          else
            assignment&.destroy!
          end
          game.update!(nominated_referee_string: free_text.to_s)
        end
      end

      render json: club_assignment_json(game.reload)
    end

    # GET /api/v2/admin/referee_assignments/club_coaches?game_id=X
    # Reduzierter Modus mit Coach-Ansetzung: alle Coaches des Landesverbands
    # mit am Spieltag gültiger Beobachtungs-Qualifikation. Anders als
    # #available_coaches ist eine gemeldete Verfügbarkeit keine Voraussetzung,
    # sondern nur ein Hinweis (`available`): In Verbänden ohne Personenebene
    # melden die Schiedsrichter:innen in der Regel keine Verfügbarkeiten, die
    # Liste wäre sonst leer.
    #
    # Zweiter Unterschied, bewusst: Die Qualifikation läuft über
    # Referee.coach_qualified, das eine Qualifikation ohne Ablaufdatum nicht
    # zählt. Dieselbe Regel gilt für den Beobachtungsbogen
    # (RefereeObservationPolicy); ein so angesetzter Coach könnte ihn sonst
    # nicht abgeben.
    def club_coaches
      game = Game.includes(game_day: { league: :game_operation }).find_by(id: params[:game_id])
      return render json: { error: 'Spiel nicht gefunden' }, status: :not_found unless game
      return unless authorize_club_coach_game!(game)

      referees = club_coach_candidates(game).order(:nachname, :vorname).to_a
      available_ids = RefereeAvailability.where(date: game.game_date || Date.current, referee_id: referees.map(&:id))
                                         .pluck(:referee_id).to_set
      excluded_clubs = RefereeClubExclusion.club_ids_by_referee(referees)

      render json: referees.map { |r|
        {
          id: r.id,
          vorname: r.vorname,
          nachname: r.nachname,
          lizenzstufe: r.lizenzstufe,
          club_id: r.club_id,
          available: available_ids.include?(r.id),
          excluded_club_ids: excluded_clubs[r.id] || []
        }
      }
    end

    # PATCH /api/v2/admin/referee_assignments/games/:game_id/club_coach
    # Reduzierter Modus mit Coach-Ansetzung: Coach setzen, tauschen oder mit
    # leerer coach_id entfernen. Wie Verein und Freitext gilt die Ansetzung
    # sofort, ohne Schritt „Veröffentlichen". Deshalb gehen die Mails hier
    # direkt raus: die Ansetzungsmail an den neuen Coach, die Änderungsmail an
    # einen abberufenen. Die Erinnerung zum Anpfiff (RefereeObservationReminder)
    # greift über Status „published" von selbst.
    def update_club_coach
      game = Game.includes(:referee_assignment, game_day: { league: :game_operation }).find_by(id: params[:game_id])
      return render json: { error: 'Spiel nicht gefunden' }, status: :not_found unless game
      # Entfernen bleibt auch nach dem Abschalten des Verbandsschalters
      # möglich. Sonst blieben angesetzte Coaches mit Erinnerung und
      # Lizenzlisten stehen, und nur ein Admin käme noch an sie heran.
      if params[:coach_id].present?
        return unless authorize_club_coach_game!(game)
      else
        return unless authorize_club_game_operation!(game.game_day.league&.game_operation_id)
      end

      reason = club_assignment_block_reason(game)
      return render json: { error: reason }, status: :unprocessable_entity if reason

      coach = nil
      if params[:coach_id].present?
        coach = club_coach_candidates(game).find_by(id: params[:coach_id])
        return render json: { error: 'Coach nicht gefunden' }, status: :not_found unless coach
      end

      assignment = game.referee_assignment
      previous_coach = assignment&.coach
      return render json: club_assignment_json(game) if previous_coach&.id == coach&.id

      ActiveRecord::Base.transaction do
        if coach
          assignment ||= game.build_referee_assignment(created_by: current_user.id)
          assignment.assign_attributes(coach_id: coach.id, status: 'published',
                                       published_at: assignment.published_at || Time.current,
                                       # Beide Marken galten dem bisherigen Coach;
                                       # der neue soll Lizenzlisten und
                                       # Erinnerung selbst bekommen.
                                       observation_reminder_sent_at: nil,
                                       license_lists_notified_at: nil,
                                       updated_by: current_user.id)
          assignment.save!
        elsif assignment.club_id.present?
          assignment.update!(coach_id: nil, updated_by: current_user.id)
        else
          # Nur der Coach hielt den Datensatz (Freitext oder nichts eingetragen):
          # ohne ihn ist er leer und muss weg, siehe #update_club_assignment.
          assignment.destroy!
        end
      end

      notify_club_coach_change(game.reload, previous_coach, coach)
      render json: club_assignment_json(game)
    end

    # GET /api/v2/admin/referee_assignments/available?date=YYYY-MM-DD&game_id=X
    def available
      date = Date.parse(params[:date]) rescue nil
      return render json: { error: 'Ungültiges Datum' }, status: :bad_request unless date

      game = Game.includes(game_day: %i[league arena]).find_by(id: params[:game_id])

      # Nur Schiris, die für den Tag aktiv ihre Verfügbarkeit hinterlegt haben,
      # kommen für eine Ansetzung infrage.
      available_ids = RefereeAvailability.where(date: date).pluck(:referee_id)

      # Verbands-Scope wie in der Verfügbarkeits-Matrix: ein LV-Ansetzer sieht nur
      # Schiris seines Verbands (inkl. via Freigabe zugeordneter Vereine), ein
      # globaler/FD-Ansetzer alle. Die Lizenz-Vorauswahl passiert clientseitig.
      # Verfügbar = hat für den Tag eine Verfügbarkeit hinterlegt (Gäste: immer,
      # siehe #selectable_referees).
      #
      # Bis #1050 fiel hier heraus, wer am selben Tag schon angesetzt war (außer
      # bei Pokalspielen). Turniere mit festem Schiri-Pool ließen sich so nicht
      # besetzen. Jetzt bleibt die Person wählbar und bringt ihre anderen
      # Ansetzungen des Tages als Hinweis mit (same_day_assignments).
      referees = scope_to_permitted_referees(
        selectable_referees(available_ids)
      ).includes(referee_taggings: :referee_tag).order(:nachname, :vorname).to_a

      # Vereine, für die die Person nicht angesetzt werden möchte (eigener Verein
      # plus genehmigte Ausschlüsse). Das Frontend warnt damit bei der Auswahl;
      # gefiltert wird bewusst nicht, die Entscheidung bleibt bei der Ansetzung.
      excluded_clubs = RefereeClubExclusion.club_ids_by_referee(referees)
      same_day = same_day_assignments(date, referees, game)

      render json: referees.map { |r|
        tags = r.referee_taggings.map(&:referee_tag).compact.sort_by { |t| t.name.to_s.downcase }
        {
          id: r.id,
          lizenznummer: r.lizenznummer,
          lizenznummer_display: r.lizenznummer_display,
          vorname: r.vorname,
          nachname: r.nachname,
          lizenzstufe: r.lizenzstufe,
          # Gäste tragen keine Lizenzstufe und stehen ohne Verfügbarkeit in der
          # Liste: Die Oberfläche kennzeichnet sie und nimmt sie aus der
          # Lizenzstufen-Vorauswahl heraus.
          guest: r.guest,
          kurzfristig_mobil: r.kurzfristig_mobil,
          # Nummer aus dem Profilabschnitt „Ansetzungsinformationen", den die
          # Schiedsrichter genau dafür ausfüllen, dass die Ansetzung sie
          # kurzfristig erreicht. Ohne sie steht das Kennzeichen „kurzfristig
          # mobil" in der Auswahl, aber kein Weg, die Person auch anzurufen.
          # Der Endpunkt hängt an authorize_person_level!, sieht also nur
          # Admin und die Ansetzer-Rolle.
          telefonnummer: r.telefonnummer,
          partner_lizenznummer: r.partner_lizenznummer,
          club_id: r.club_id,
          excluded_club_ids: excluded_clubs[r.id] || [],
          same_day_assignments: same_day[r.id] || [],
          tags: tags.map { |t| { id: t.id, name: t.name, color: t.color } }
        }
      }
    end

    # GET /api/v2/admin/referee_assignments/available_coaches?date=YYYY-MM-DD&game_id=X
    # Mögliche Schiedsrichtercoaches: Schiedsrichter mit gültiger Beobachtungs-
    # Zusatzlizenz (Qualifikationstyp „B…") und hinterlegter Verfügbarkeit am Spieltag.
    def available_coaches
      date = Date.parse(params[:date]) rescue nil
      return render json: { error: 'Ungültiges Datum' }, status: :bad_request unless date

      available_ids = RefereeAvailability.where(date: date).pluck(:referee_id)

      # Verbands-Scope wie in #available/#availability: ein LV-Ansetzer sieht
      # nur Coaches des eigenen Verbands (inkl. via Freigabe zugeordneter
      # Vereine), ein globaler/FD-Ansetzer alle.
      referees = scope_to_permitted_referees(
        selectable_referees(available_ids)
      )
                 .joins(referee_qualifications: :referee_qualification_type)
                 .where('referee_qualification_types.name LIKE ?', 'B%')
                 .where('referee_qualifications.valid_until IS NULL OR referee_qualifications.valid_until >= ?', date)
                 .distinct
                 .order(:nachname, :vorname)
                 .to_a

      excluded_clubs = RefereeClubExclusion.club_ids_by_referee(referees)
      # Wie in #available (#1050): Hinweis auf andere Ansetzungen des Tages,
      # auch auf Einsätze als Schiedsrichter, nicht nur als Coach.
      game = Game.includes(game_day: %i[league arena]).find_by(id: params[:game_id])
      same_day = same_day_assignments(date, referees, game)

      render json: referees.map { |r|
        {
          id: r.id,
          lizenznummer: r.lizenznummer,
          lizenznummer_display: r.lizenznummer_display,
          vorname: r.vorname,
          nachname: r.nachname,
          lizenzstufe: r.lizenzstufe,
          guest: r.guest,
          # Wie in #available: Coaches werden ebenso kurzfristig disponiert,
          # und die Oberfläche zeigt die Nummer nur zum Kennzeichen. Ohne das
          # Kennzeichen im selben Datensatz bliebe sie bei Coaches unsichtbar.
          kurzfristig_mobil: r.kurzfristig_mobil,
          telefonnummer: r.telefonnummer,
          club_id: r.club_id,
          excluded_club_ids: excluded_clubs[r.id] || [],
          same_day_assignments: same_day[r.id] || []
        }
      }
    end

    # POST /api/v2/admin/referee_assignments
    def create
      return unless authorize_game_scope!(Game.find_by(id: assignment_params[:game_id]))

      assignment = RefereeAssignment.new(assignment_params)
      assignment.created_by = current_user.id
      assignment.updated_by = current_user.id

      if assignment.save
        render json: assignment_json(assignment.reload), status: :created
      else
        render json: { errors: assignment.errors.full_messages }, status: :unprocessable_entity
      end
    end

    # PUT /api/v2/admin/referee_assignments/:id
    def update
      assignment = RefereeAssignment.find(params[:id])
      # Sowohl das bestehende als auch das Ziel-Spiel müssen im Scope liegen
      # (game_id ist über assignment_params änderbar).
      return unless authorize_game_scope!(assignment.game)

      target_game_id = assignment_params[:game_id]
      return if target_game_id.present? && !authorize_game_scope!(Game.find_by(id: target_game_id))

      assignment.updated_by = current_user.id

      # Besetzung vor dem Update merken, um bei veröffentlichten Ansetzungen eine
      # echte Änderung (Schiri-Menge oder Coach) zu erkennen.
      was_published = assignment.status == 'published'
      previous_lineup = assignment_lineup(assignment)
      previous_official_ids = assignment_official_ids(assignment)
      previous_public_string = assignment_public_string(assignment)

      if assignment.update(assignment_params)
        assignment.reload
        if was_published
          if assignment.club_assignment?
            # Vereins-Ansetzung: öffentlichen Spielplan auf den Vereinsnamen
            # setzen. Es geht keine Mail an den Verein – aber zuvor angesetzte
            # (und bereits benachrichtigte) Schiris/Coach müssen über ihre
            # Abberufung informiert werden.
            new_string = assignment_public_string(assignment)
            assignment.game.update!(nominated_referee_string: new_string.to_s) if new_string != previous_public_string
            notify_removed_officials(assignment, previous_official_ids, new_string)
            refresh_license_lists(assignment)
          elsif assignment_lineup(assignment) != previous_lineup
            notify_published_lineup_change(assignment, previous_official_ids)
            refresh_license_lists(assignment)
          end
        end
        render json: assignment_json(assignment)
      else
        render json: { errors: assignment.errors.full_messages }, status: :unprocessable_entity
      end
    rescue ActiveRecord::RecordNotFound
      head :not_found
    end

    # POST /api/v2/admin/referee_assignments/:id/notify
    def notify
      assignment = RefereeAssignment.find(params[:id])
      return unless authorize_game_scope!(assignment.game)

      # game_days.date ist eine Textspalte; ein unplausibler Eintrag ergab hier
      # nil und ließ die Mail beim Formatieren des Datums scheitern – still, im
      # Hintergrund-Job, während die Oberfläche „benachrichtigt" meldete. Ohne
      # Datum hat die Nachricht ohnehin keinen Inhalt („du bist vorläufig für den
      # … eingeplant"), deshalb gar nicht senden und den Grund zurückmelden.
      date = begin
        Date.parse(assignment.game.game_day.date)
      rescue Date::Error, TypeError
        nil
      end

      if date.nil?
        return render json: { message: 'Das Datum des Spieltags ist nicht lesbar. Bitte zuerst korrigieren.' },
                      status: :unprocessable_entity
      end

      assignment.referees.each do |referee|
        next unless referee.email.present?
        RefereeMailer.tentative_assignment_notification(referee, date).deliver_later
      end

      assignment.update_column(:notified_tentative_at, Time.current)
      render json: assignment_json(assignment.reload)
    rescue ActiveRecord::RecordNotFound
      head :not_found
    end

    # POST /api/v2/admin/referee_assignments/:id/publish
    def publish
      assignment = RefereeAssignment.find(params[:id])
      game = assignment.game
      raise ActiveRecord::RecordNotFound unless game

      return unless authorize_game_scope!(game)

      public_string = assignment_public_string(assignment)

      ActiveRecord::Base.transaction do
        assignment.update!(status: 'published', published_at: Time.current, updated_by: current_user.id)
        game.update!(nominated_referee_string: public_string) if public_string.present?
      end

      # Die Lizenzlisten reisen normalerweise NICHT mit der Ansetzungsmail: Der
      # Link ist nur bis zum Tag nach dem Spiel gültig, angesetzt wird aber oft
      # Wochen vorher. Sie kommen deshalb im Wochenlauf wenige Tage vor dem Spiel
      # (RefereeLicenseListNotifier).
      #
      # Ausnahme: Liegt das Spiel schon im Fenster des nächsten Wochenlaufs, käme
      # keine Mail mehr davor, und eine kurzfristige Ansetzung würde die Listen
      # also nie bekommen. Dann gehen sie direkt hier mit, und die Ansetzung wird als
      # benachrichtigt markiert, damit der Wochenlauf sie nicht wiederholt.
      link = LicenseListLink.new(game)
      imminent = RefereeLicenseListNotifier.window_covers?(game.game_date)
      license_list_url = imminent ? link.url : nil
      expires_at = license_list_url.present? ? link.expires_at : nil

      coach = assignment.coach
      assignment.referees.each do |referee|
        next unless referee.email.present?
        partner = assignment.referees.find { |r| r.id != referee.id }
        # Bewusst die Kontaktadresse und nicht notification_emails: Der Wert
        # wird dem Schiedsrichter als mailto-Link angezeigt, nicht als
        # Empfänger genutzt. Die ausgewählten Vereinsmanager sind eine interne
        # Verteilerliste und gehören nicht in fremde Post.
        RefereeMailer.published_assignment_notification(
          referee,
          game,
          partner,
          game.game_day.club&.contact_email,
          coach:,
          license_list_url:,
          license_expires_at: expires_at
        ).deliver_later
      end

      # Der Coach erhält dieselben Details/Lizenzlisten plus die Namen der Schiris
      # (bzw. bei einer Vereins-Ansetzung den Namen des angesetzten Vereins).
      if coach&.email.present?
        official_names = if assignment.club_assignment?
                           assignment.club&.name.to_s
                         else
                           assignment.referees.map { |r| "#{r.vorname} #{r.nachname}" }.join(', ')
                         end
        RefereeMailer.published_coach_notification(
          coach,
          game,
          official_names,
          game.game_day.club&.contact_email,
          license_list_url:,
          license_expires_at: expires_at
        ).deliver_later
      end

      assignment.update_column(:license_lists_notified_at, Time.current) if license_list_url.present?

      notify_host_if_complete(game.game_day)

      render json: assignment_json(assignment.reload)
    rescue ActiveRecord::RecordNotFound
      head :not_found
    end

    # PATCH /api/v2/admin/referee_assignments/games/:game_id/notes
    # Freitext-Spielinformationen des Ansetzers („Zusätzliche Spielinformationen").
    # Sichtbar nur für die ansetzenden Rollen und – nach dem Veröffentlichen –
    # für das angesetzte Gespann; nie für die Mannschaften oder öffentlich
    # (siehe Game#serializable_hash).
    def update_notes
      game = Game.find_by(id: params[:game_id])
      return unless authorize_game_scope!(game)

      notes = notes_params[:referee_notes].to_s.strip
      game.update!(
        referee_notes: notes.presence,
        referee_notes_updated_at: Time.current,
        referee_notes_updated_by: current_user.id
      )

      render json: notes_json(game)
    end

    # GET /api/v2/admin/referee_assignments/availability?season_id=X&date_from=&date_to=
    # Wochenend-Verfügbarkeitsmatrix („war room") für alle aktiven Schiedsrichter
    # des eigenen Verbands: je Schiri × Spielwochenende ein Status
    # verfügbar (Verfügbarkeit hinterlegt) | nicht verfügbar | angesetzt (bereits eingeteilt).
    def availability
      go_ids = assigner_scope_go_ids

      gd_scope = GameDay.joins(:league, :games)
      gd_scope = gd_scope.where(leagues: { game_operation_id: go_ids }) if go_ids
      gd_scope = gd_scope.where(leagues: { season_id: params[:season_id] }) if params[:season_id].present?
      if params[:date_from].present?
        gd_scope = gd_scope.where("TO_DATE(game_days.date, 'YYYY-MM-DD') >= ?", params[:date_from])
      end
      if params[:date_to].present?
        gd_scope = gd_scope.where("TO_DATE(game_days.date, 'YYYY-MM-DD') <= ?", params[:date_to])
      end

      # Spielanzahl je Datum (string 'YYYY-MM-DD').
      games_per_date = gd_scope.group('game_days.date').count
      game_dates = games_per_date.keys.compact

      # Wochenenden (Sa) aus den Spieldaten ableiten.
      weekends = {} # sat_str => { dates: Array, game_count: Integer }
      game_dates.each do |date_str|
        d = Date.parse(date_str) rescue next
        sat = weekend_saturday(d)
        bucket = (weekends[sat.to_s] ||= { dates: [], game_count: 0 })
        bucket[:dates] << date_str
        bucket[:game_count] += games_per_date[date_str]
      end

      # Verfügbarkeiten und Ansetzungen nur für die relevanten Spieldaten vorladen.
      date_objs = game_dates.filter_map { |s| Date.parse(s) rescue nil }
      available = Hash.new { |h, k| h[k] = [] }
      RefereeAvailability.where(date: date_objs).pluck(:referee_id, :date).each do |rid, d|
        available[rid] << d.to_s
      end

      assigned = Hash.new { |h, k| h[k] = [] }
      RefereeAssignment.where(status: %w[tentative published])
                       .joins(game: :game_day)
                       .where(game_days: { date: game_dates })
                       .pluck(:referee1_id, :referee2_id, 'game_days.date')
                       .each do |r1, r2, date_str|
        assigned[r1] << date_str if r1
        assigned[r2] << date_str if r2
      end

      # Schiri-Bestand identisch zum Schiri-Admin: globale Rolle (inkl. Bundes-
      # Spielbetrieb FD) sieht alle Referees, sonst die des eigenen LV. Bewusst
      # über scope_to_permitted_referees statt go_ids – referees.game_operation_id
      # ist oft leer, die Verbandszuordnung läuft v. a. über den Verein.
      # Gäste haben kein Ablaufdatum und fielen durch #active heraus; sie stehen
      # in der Matrix, damit eine Gast-Ansetzung im Bild des Wochenendes
      # auftaucht statt zu fehlen.
      #
      # Aber nur die mit Bezug zu diesem Fenster: Ein Gast kann keine
      # Verfügbarkeit hinterlegen, seine Zeile wäre also an jedem Wochenende
      # durchgehend rot — so viele dauerhaft rote Zeilen, wie es
      # Gast-Datensätze gibt, und sie verschieben zusätzlich die Summen unter
      # den Wochenenden. Angesetzt oder gemeldet ist der Bezug, den es braucht.
      relevant_guest_ids = (assigned.keys + available.keys).uniq
      referees = scope_to_permitted_referees(
        Referee.active.or(Referee.canonical.where(guest: true, id: relevant_guest_ids))
      ).order(:nachname, :vorname)

      sorted_keys = weekends.keys.sort
      render json: {
        weekends: sorted_keys.map do |sat|
          {
            key: sat,
            saturday: sat,
            sunday: (Date.parse(sat) + 1).to_s,
            game_count: weekends[sat][:game_count]
          }
        end,
        referees: referees.map do |r|
          available_dates = available[r.id]
          assigned_dates = assigned[r.id]
          states = {}
          sorted_keys.each do |sat|
            wdates = weekends[sat][:dates]
            states[sat] = if wdates.any? { |d| assigned_dates.include?(d) }
                            'assigned'
                          elsif wdates.any? { |d| available_dates.include?(d) }
                            'available'
                          else
                            'unavailable'
                          end
          end
          {
            id: r.id,
            lizenznummer_display: r.lizenznummer_display,
            vorname: r.vorname,
            nachname: r.nachname,
            lizenzstufe: r.lizenzstufe,
            guest: r.guest,
            states:
          }
        end
      }
    end

    private

    # Kandidaten für eine Ansetzung an einem Tag: alle mit hinterlegter
    # Verfügbarkeit — plus die Gäste.
    #
    # Gäste sind Aushilfen ohne eigene Zuständigkeit im Verband (meist aus dem
    # Ausland oder einem anderen Verband) und haben im Regelfall kein
    # Selbstverwaltungskonto, können also gar keine Verfügbarkeit hinterlegen.
    # Verlangte die Auswahl auch von ihnen eine, blieben sie dauerhaft
    # unansetzbar. Sie stehen deshalb ohne diese Bedingung in der Liste; ob sie
    # können, klärt die Ansetzung wie bisher direkt mit ihnen.
    #
    # Der Verbands-Scope gilt für Gäste unverändert (scope_to_permitted_referees
    # beim Aufrufer): Ein Gast ohne Verein und ohne Spielbetrieb ist damit nur
    # für Admin und die bundesweite Ansetzung sichtbar.
    #
    # `canonical` auf beiden Zweigen: Bis hierher hielt das `guest: false` der
    # Aufrufer eine aufgelöste Gast-Dublette auch auf der Verfügbarkeits-Seite
    # heraus. Ohne es käme ein gemergter Gast, der vor dem Zusammenführen einen
    # Termin gemeldet hat, über `where(id: available_ids)` zurück in die
    # Auswahl — mit dem aufgelösten Datensatz. Für reguläre Schiedsrichter ist
    # `canonical` dieselbe Regel, die die Verfügbarkeits-Matrix über
    # `Referee.active` ohnehin anwendet.
    def selectable_referees(available_ids)
      Referee.canonical.where(id: available_ids).or(Referee.canonical.where(guest: true))
    end

    # Andere Ansetzungen des Tages je Kandidat (#1050). Details zu vorläufigen
    # Ansetzungen nur im eigenen Bereich des Ansetzers, siehe
    # RefereeDayAssignments.
    def same_day_assignments(date, referees, game)
      RefereeDayAssignments.new(
        date:, referee_ids: referees.map(&:id), target_game: game,
        detail_go_ids: assigner_scope_go_ids
      ).by_referee
    end

    # Wie #same_day_assignments, für alle Spiele der Liste mit angesetzten
    # Personen auf einmal (eine Abfrage).
    def same_day_for_games(games)
      people = games.each_with_object({}) do |g, h|
        a = g.referee_assignment
        ids = [a&.referee1_id, a&.referee2_id, a&.coach_id].compact.uniq
        h[g.id] = ids if ids.any?
      end
      RefereeDayAssignments.for_games(games, people, detail_go_ids: assigner_scope_go_ids)
    end

    # Samstag des Spielwochenendes für ein Datum: So → Vortag (Sa),
    # Sa → selbst, Mo–Fr → kommender Sa (Fr-Spiele zählen zum folgenden Wochenende).
    def weekend_saturday(date)
      case date.wday
      when 0 then date - 1
      when 6 then date
      else date + (6 - date.wday)
      end
    end

    # Genau eine zusammenfassende Mail an den Ausrichter, sobald *alle* Spiele
    # des Spieltags eine veröffentlichte Ansetzung haben. host_notified_at
    # verhindert Doppelversand bei erneutem/nachträglichem Veröffentlichen.
    def notify_host_if_complete(game_day)
      return if game_day.nil? || game_day.host_notified_at.present?
      return if game_day.club&.notification_emails.blank?

      # Spiele einer entschiedenen Serie werden nicht angesetzt (#1010).
      game_ids = game_day.games_taking_place.map(&:id)
      return if game_ids.empty?
      return unless RefereeAssignment.published.where(game_id: game_ids).count == game_ids.size

      GameDayMailer.published_referees_to_host(game_day).deliver_later
      game_day.update_column(:host_notified_at, Time.current)
    end

    # Vergleichsstruktur der Besetzung: Schiris als Menge (Positionstausch
    # Schiri 1 ↔ 2 ist keine echte Änderung), Coach separat.
    def assignment_lineup(assignment)
      {
        referees: [assignment.referee1_id, assignment.referee2_id].compact.sort,
        coach: assignment.coach_id
      }
    end

    def assignment_official_ids(assignment)
      [assignment.referee1_id, assignment.referee2_id, assignment.coach_id].compact
    end

    # Zuvor angesetzte (und bereits benachrichtigte) Schiris/Coach, die durch die
    # neue Besetzung nicht mehr angesetzt sind – etwa beim Wechsel einer
    # veröffentlichten Ansetzung auf einen Verein – über die Änderung informieren.
    def notify_removed_officials(assignment, previous_official_ids, new_official_names)
      removed_ids = previous_official_ids - assignment_official_ids(assignment)
      return if removed_ids.empty?

      game = assignment.game
      Referee.where(id: removed_ids).each do |referee|
        next if referee.email.blank?

        RefereeMailer.updated_assignment_notification(referee, game, new_official_names.to_s, nil).deliver_later
      end
    end

    # Eine veröffentlichte Ansetzung wurde umbesetzt: öffentlichen Spielplan
    # (nominated_referee_string) aktualisieren und je *eine* Update-Mail an die
    # alten und neuen Schiris/den Coach sowie an den Ausrichter senden.
    def notify_published_lineup_change(assignment, previous_official_ids)
      game = assignment.game

      parts = assignment.referees.map { |r| public_referee_name(r) }
      # Immer schreiben (auch leer): Werden alle Schiris entfernt, muss der
      # öffentliche Spielplan die alten Namen verlieren – nicht stehen lassen.
      game.update!(nominated_referee_string: parts.join(' / '))

      official_names = assignment.referees.map { |r| "#{r.vorname} #{r.nachname}" }.join(', ')
      coach = assignment.coach

      affected_ids = (previous_official_ids + assignment_official_ids(assignment)).uniq
      Referee.where(id: affected_ids).each do |referee|
        next if referee.email.blank?
        RefereeMailer.updated_assignment_notification(referee, game, official_names, coach).deliver_later
      end

      GameDayMailer.updated_referees_to_host(game).deliver_later if game.game_day.club&.notification_emails.present?
    end

    # Nach einer Umbesetzung: Wer neu im Gespann ist, hat noch keine Lizenzlisten,
    # und die Marke der Ansetzung würde den Wochenlauf davon abhalten, sie zu
    # schicken. Marke löschen, und liegt vor dem Spiel kein Lauf mehr, sofort
    # verschicken (der Notifier prüft das Fenster selbst).
    #
    # Wer die Listen schon hatte, bekommt sie dabei ein zweites Mal. Das ist das
    # kleinere Übel: Ohne diesen Schritt stünde ein kurzfristig nachgesetzter
    # Schiedsrichter am Spieltag ganz ohne Liste da.
    def refresh_license_lists(assignment)
      assignment.update_column(:license_lists_notified_at, nil)
      RefereeLicenseListNotifier
        .new(assignments: RefereeAssignment.where(id: assignment.id))
        .run(deliver_now: false)
    end

    # authorize_assigner! liegt in RefereeScoping, weil auch die Pflege der
    # Vereins-Ausschlusslisten dasselbe Rollen-Gate braucht.

    # Fine-grained: Ein nicht-globaler Ansetzer darf nur Spiele in seinem
    # game_operation-Scope ansetzen/benachrichtigen/veröffentlichen.
    # Gibt false zurück und rendert 403, wenn das Spiel außerhalb des Scopes liegt.
    def authorize_game_scope!(game)
      unless game
        render json: { error: 'Spiel nicht gefunden' }, status: :not_found
        return false
      end

      go_ids = assigner_scope_go_ids
      return true if go_ids.nil? # Admin

      go_id = game.game_day&.league&.game_operation_id
      return true if go_id.present? && go_ids.include?(go_id)

      render json: { error: 'Nicht berechtigt' }, status: :forbidden
      false
    end

    # game_operation_ids, für die der aktuelle Nutzer ansetzen darf.
    # nil = unbeschränkt (Admin).
    #
    # Liest die game_operation_ids direkt aus den Roh-Permissions der Ansetzer-Rolle
    # (user_group_id == 7) statt aus permission_hash[:ansetzer]. Damit umgehen wir die
    # in User#permission_hash enthaltene Hochstufung einer Bundes-GO (FD, ohne
    # state_association_id) auf [0] = „alle Verbände" – sonst sähe der FD-Ansetzer auch
    # Spiele fremder Landesverbände (#351, 4.3). Jeder Ansetzer setzt nur für seine
    # eigene(n) game_operation_id(s) an.
    def assigner_scope_go_ids
      return nil if permission_hash[:admin].present?

      go_ids = current_user.permissions
                           .select { |p| p['user_group_id'].to_i == 7 }
                           .map { |p| p['game_operation_id'].to_i }
                           .uniq
      # Explizit global (0) oder einzeln auf *alle* Spielbetriebe berechtigt →
      # keine Einschränkung. Nur die permission_hash-Hochstufung einer einzelnen
      # Bundes-GO auf „alle Verbände" wird hier bewusst NICHT übernommen.
      return nil if go_ids.include?(0) || (GameOperation.pluck(:id) - go_ids).empty?

      go_ids
    end

    # Welche der beiden Ansichten der Nutzer bedient. Spiegelt
    # User#permissions_items (referee_assignment_club_mode): die Personenebene
    # gewinnt, Admin bleibt im Personen-Weg.
    def club_level_view?
      return @club_level_view if defined?(@club_level_view)

      ph = permission_hash
      @club_level_view = ph[:admin].blank? &&
                         !current_user.referee_assignment_active_for_ansetzer?(ph) &&
                         current_user.referee_assignment_club_mode_for_rsk?(ph)
    end

    # Spielbetriebe, für die im reduzierten Modus gepflegt werden darf: die der
    # RSK-Rolle (user_group_id == 3), begrenzt auf Verbände, die tatsächlich im
    # Vereins-Modus stehen.
    #
    # Wie assigner_scope_go_ids bewusst aus den Roh-Permissions und nicht aus
    # permission_hash[:rsk]: dort wird eine Bundes-GO (FD, ohne
    # state_association_id) auf [0] = „alle Verbände" hochgestuft, was den Scope
    # über fremde Landesverbände öffnen würde (#351, 4.3).
    def club_mode_scope_go_ids
      return @club_mode_scope_go_ids if defined?(@club_mode_scope_go_ids)

      go_ids = current_user.permissions
                           .select { |p| p['user_group_id'].to_i == 3 }
                           .map { |p| p['game_operation_id'].to_i }
                           .reject(&:zero?)
                           .uniq
      @club_mode_scope_go_ids =
        GameOperation.where(id: go_ids)
                     .includes(:state_association)
                     .select { |go| go.state_association&.club_level_assignment_active? }
                     .map(&:id)
    end

    # Scope der Spieleliste je Ansicht. nil = unbeschränkt (Admin).
    def view_scope_go_ids
      club_level_view? ? club_mode_scope_go_ids : assigner_scope_go_ids
    end

    # Überhaupt Zugang zum Modul: Admin, aktive Ansetzer-Rolle oder RSK im
    # reduzierten Modus.
    def authorize_assignment_access!
      ph = permission_hash
      return if ph[:admin].present?
      return if ph[:ansetzer].present? && current_user.referee_assignment_active_for_ansetzer?(ph)
      return if current_user.referee_assignment_club_mode_for_rsk?(ph)

      render json: { error: 'Nicht berechtigt' }, status: :forbidden
    end

    # Personen-Weg (Weg 2): nur Admin und die Ansetzer-Rolle. Hält die RSK aus
    # Verfügbarkeiten, Benachrichtigungen und der Personen-Besetzung heraus, auch
    # wenn sie über den reduzierten Modus im Modul ist.
    def authorize_person_level!
      ph = permission_hash
      return if ph[:admin].present?
      return if ph[:ansetzer].present? && current_user.referee_assignment_active_for_ansetzer?(ph)

      render json: { error: 'Nicht berechtigt' }, status: :forbidden
    end

    # Reduzierter Modus (Weg 3): nur wer ihn tatsächlich sieht. Ein Admin oder
    # Ansetzer hat dafür den Personen-Weg und würde hier an der Sperre für
    # markierte Spiele vorbeiarbeiten.
    def authorize_club_level!
      return if club_level_view?

      render json: { error: 'Nicht berechtigt' }, status: :forbidden
    end

    # Warum dieses Spiel im reduzierten Modus nicht bearbeitet werden darf –
    # oder nil, wenn es frei ist.
    #
    # Die Personen-Markierung allein reicht als Sperre nicht: Beim Veröffentlichen
    # überschreibt der Personen-Weg den Freitext mit den Schiedsrichter-Namen, der
    # alte Sentinel war danach weg. Die Migration konnte solche Spiele deshalb
    # nicht erkennen, sie stehen mit person_level_assignment = false im Bestand.
    # Schaltet ein Verband später von der Personenebene auf den reduzierten Modus,
    # tauchten sie hier unmarkiert auf – und ein Freitext-Eintrag würfe die
    # bereits benachrichtigten Schiedsrichter kommentarlos aus dem Spiel. Eine
    # Ansetzung mit Personen ist deshalb ebenfalls tabu; abberufen wird
    # ausschließlich im Personen-Weg, der die Betroffenen per Mail informiert.
    def club_assignment_block_reason(game)
      return 'Dieses Spiel wird personenscharf angesetzt.' if game.person_level_assignment?

      # Über die Fremdschlüssel statt über #referees: das lädt die
      # Schiedsrichter-Datensätze nicht und hält die Spieleliste, die diese
      # Prüfung je Zeile aufruft, frei von N+1-Abfragen.
      assignment = game.referee_assignment
      if assignment && (assignment.referee1_id.present? || assignment.referee2_id.present?)
        return 'Für dieses Spiel ist bereits ein Gespann angesetzt. Änderungen laufen über die Ansetzung.'
      end

      # Die Liste zeigt nur künftige Spiele; über die API ließe sich sonst der
      # öffentliche Eintrag eines längst gespielten Spiels umschreiben.
      return 'Dieses Spiel hat bereits begonnen.' if game.started?

      nil
    end

    # Vereine der Mannschaften einer Liga – Auswahl und Prüfung im reduzierten
    # Modus lesen dieselbe Liste.
    def league_assignment_clubs(league)
      return [] unless league

      league.teams.map(&:all_clubs).flatten.compact.uniq
    end

    # Liegt dieser Spielbetrieb im Vereins-Modus-Scope des Nutzers? Verhindert,
    # dass eine RSK mit mehreren Verbänden in einen Verband schreibt, der auf der
    # Personenebene arbeitet.
    def authorize_club_game_operation!(go_id)
      return true if go_id.present? && club_mode_scope_go_ids.include?(go_id)

      render json: { error: 'Nicht berechtigt' }, status: :forbidden
      false
    end

    # Vereins-Ansetzung: RefereeAssignment mit club_id und ohne Personen, damit
    # der Verein seine Schiris später selbst benennen kann (dafür ist club_id da,
    # siehe #403). Direkt „published" samt Vereinsname im Spielplan – der
    # Mailversand hängt an den Aktionen #notify/#publish, nicht am Status, hier
    # geht also bewusst keine Nachricht raus.
    def assign_club_to_game!(game, club)
      ActiveRecord::Base.transaction do
        assignment = game.referee_assignment || game.build_referee_assignment
        assignment.assign_attributes(
          club_id: club.id,
          referee1_id: nil,
          referee2_id: nil,
          status: 'published',
          published_at: Time.current,
          updated_by: current_user.id
        )
        assignment.save!
        game.update!(nominated_referee_string: club.name.to_s)
      end
    end

    # Darf in diesem Spiel ein Coach im reduzierten Modus angesetzt werden?
    # Liegt der Spielbetrieb im Scope der RSK und hat sein Landesverband die
    # Coach-Ansetzung eingeschaltet?
    #
    # Je Spielbetrieb zwischengespeichert: Die Spieleliste fragt für jede Zeile,
    # und bei einem Kind-LV liest der Schalter am Verbund.
    def club_coach_assignment_allowed?(game)
      go = game.game_day&.league&.game_operation
      return false unless go && club_mode_scope_go_ids.include?(go.id)

      @club_coach_assignment_allowed ||= {}
      return @club_coach_assignment_allowed[go.id] if @club_coach_assignment_allowed.key?(go.id)

      @club_coach_assignment_allowed[go.id] = go.state_association&.club_level_coach_assignment_active? || false
    end

    def authorize_club_coach_game!(game)
      return true if club_coach_assignment_allowed?(game)

      render json: { error: 'Nicht berechtigt' }, status: :forbidden
      false
    end

    # Wählbare Coaches für ein Spiel, dieselbe Regel wie #club_coaches.
    def club_coach_candidates(game)
      date = game.game_date || Date.current
      go_id = game.game_day.league.game_operation_id
      base = Referee.canonical.coach_qualified(date)
      base.where(club_id: lv_club_ids([go_id])).or(base.where(game_operation_id: go_id))
    end

    # Öffentlicher Eintrag des Gespanns, wie ihn der Coach in seiner Mail sieht:
    # der angesetzte Verein oder der Freitext im Spielplan.
    def club_official_names(game)
      assignment = game.referee_assignment
      return assignment.club.name.to_s if assignment&.club_assignment? && assignment.club

      game.nominated_referee_string.to_s
    end

    def notify_club_coach_change(game, previous_coach, coach)
      official_names = club_official_names(game)
      if previous_coach&.email.present?
        RefereeMailer.updated_assignment_notification(previous_coach, game, official_names, coach).deliver_later
      end
      return unless coach&.email.present?

      link = LicenseListLink.new(game)
      imminent = RefereeLicenseListNotifier.window_covers?(game.game_date)
      license_list_url = imminent ? link.url : nil
      RefereeMailer.published_coach_notification(
        coach,
        game,
        official_names,
        game.game_day.club&.contact_email,
        license_list_url:,
        license_expires_at: license_list_url.present? ? link.expires_at : nil
      ).deliver_later
      # Wie in #publish: Die Listen sind schon mitgereist, der Wochenlauf
      # soll sie nicht ein zweites Mal schicken.
      game.referee_assignment.update_column(:license_lists_notified_at, Time.current) if license_list_url.present?
    end

    def club_assignment_json(game)
      assignment = game.referee_assignment
      {
        game_id: game.id,
        nominated_referee_string: game.nominated_referee_string,
        assignment_club_id: assignment&.club_id,
        assignment_id: assignment&.id,
        coach_id: assignment&.coach_id,
        coach_name: assignment&.coach && "#{assignment.coach.vorname} #{assignment.coach.nachname}"
      }
    end

    def assignment_params
      params.require(:assignment).permit(:game_id, :referee1_id, :referee2_id, :coach_id, :club_id, :status)
    end

    def notes_params
      params.require(:game).permit(:referee_notes)
    end

    def notes_json(game)
      {
        game_id: game.id,
        referee_notes: game.referee_notes,
        referee_notes_updated_at: game.referee_notes_updated_at&.iso8601,
        referee_notes_updated_by_name: note_author_names([game])[game.referee_notes_updated_by]
      }
    end

    # Anzeigenamen der letzten Bearbeiter:innen der Notizen, gebündelt aufgelöst
    # (die Ansetzung eines Verbands teilen sich mehrere Personen – ohne Namen
    # wäre nicht erkennbar, wessen Hinweis am Spiel steht).
    def note_author_names(games)
      ids = games.filter_map(&:referee_notes_updated_by).uniq
      return {} if ids.empty?

      User.where(id: ids).pluck(:id, :first_name, :last_name).to_h do |id, first, last|
        [id, [first, last].compact_blank.join(' ').presence]
      end
    end

    # officials = die laut Spielbericht tatsächlich eingesetzten Schiedsrichter,
    # positionstreu je Slot (nil = kein Eintrag). Nur #index füllt sie; die
    # Einzel-Antworten von create/update/notify/publish liefern eine leere Liste,
    # weil dort noch niemand gepfiffen haben kann.
    def assignment_json(a, officials = nil)
      {
        id: a.id,
        game_id: a.game_id,
        status: a.status,
        notified_tentative_at: a.notified_tentative_at&.iso8601,
        published_at: a.published_at&.iso8601,
        referee1: a.referee1 ? referee_stub(a.referee1) : nil,
        referee2: a.referee2 ? referee_stub(a.referee2) : nil,
        coach: a.coach ? referee_stub(a.coach) : nil,
        club: a.club ? { id: a.club.id, name: a.club.name } : nil,
        officials: officials || [],
        game: game_stub(a.game)
      }
    end

    # Tatsächlich eingesetzte Schiedsrichter je Spiel, gebündelt aufgelöst.
    # Game#officiating_referees würde pro Ansetzung eine eigene Referee-Abfrage
    # auslösen – bei einer ganzen Saison sind das hunderte.
    def officiating_by_game(assignments)
      games = assignments.filter_map(&:game)
      pks = games.flat_map { |g| Array(g.officiating_referee_ids) }
                 .map(&:to_i).reject(&:zero?).uniq
      by_id = pks.any? ? Referee.where(id: pks).index_by(&:id) : {}

      games.index_by(&:id).transform_values { |g| officiating_slots(g, by_id) }
    end

    # Pro Slot (Schiri 1/2) der eingesetzte Schiedsrichter: bevorzugt der
    # verknüpfte Referee-Datensatz aus officiating_referee_ids, sonst der
    # Klartext-Name aus dem Bericht (Gäste/Altdaten ohne Referee-Record).
    # Leere Slots bleiben nil, damit die Anzeige positionstreu auf die
    # Ansetzung zurückfallen kann.
    def officiating_slots(game, by_id)
      pks = Array(game.officiating_referee_ids).map(&:to_i)
      [game.referee1_string, game.referee2_string].each_with_index.map do |str, slot|
        referee = pks[slot].to_i.positive? ? by_id[pks[slot]] : nil
        name = referee ? "#{referee.nachname}, #{referee.vorname}" : report_referee_name(str)
        name.present? ? { id: referee&.id, name: name } : nil
      end
    end

    # Name aus dem Spielbericht, ohne die vorangestellte Lizenznummer.
    #
    # Die Spalte ist historisch uneinheitlich befüllt: aktuelle Einträge stehen
    # als "<lizenznummer> Nachname, Vorname", Altdaten-Importe als
    # "<lizenznummer> Vorname Nachname", teils mit führenden Tabs/Leerzeichen.
    # Ein leerer Slot ist "0 , ". Deshalb erst trimmen, dann die Nummer
    # abschneiden – sonst bliebe sie bei eingerückten Werten im Namen stehen.
    # Manche Einträge bestehen nur aus der Lizenznummer; dann bleibt nichts
    # übrig und der Slot gilt als leer, statt die Nummer als Namen auszugeben.
    #
    # Die Reihenfolge des Restes lassen wir unangetastet: aus "Vorname Nachname"
    # verlässlich einen Nachnamen zu raten geht bei mehrteiligen Namen schief.
    # Angezeigt wird also, was im Bericht steht.
    def report_referee_name(str)
      name = str.to_s.strip.sub(/\A\d+\s*/, '').strip
      name.gsub(/[\s,]/, '').present? ? name : nil
    end

    # Öffentliche Schiedsrichter-Angabe im Spielplan (nominated_referee_string):
    # bei Vereins-Ansetzung der Vereinsname, sonst die Schiedsrichter-Namen.
    def assignment_public_string(assignment)
      if assignment.club_assignment?
        assignment.club&.name.to_s
      else
        assignment.referees.map { |r| public_referee_name(r) }.join(' / ')
      end
    end

    # Name für den öffentlichen Spielplan. Die echte Lizenznummer gehört dort
    # hin, `lizenznummer_display` aber nicht: Für einen Gast liefert es die
    # Ersatzform `G-<id>` — die interne Datenbank-ID, für den Leser des
    # Spielplans sinnfrei. Vor der Ansetzbarkeit von Gästen konnte sie hier
    # nicht auftreten.
    def public_referee_name(referee)
      [referee.lizenznummer&.to_s.presence, "#{referee.nachname}, #{referee.vorname}"]
        .compact.join(' ')
    end

    def referee_stub(r)
      {
        id: r.id,
        lizenznummer_display: r.lizenznummer_display,
        vorname: r.vorname,
        nachname: r.nachname,
        lizenzstufe: r.lizenzstufe,
        guest: r.guest,
        partner_lizenznummer: r.partner_lizenznummer,
        # Kontakt zum angesetzten Gespann, für den dringenden Fall am Spieltag
        # (#643). Ausgeliefert an alle, die #index erreichen: Admin, aktive
        # Ansetzer und eine LV-RSK im reduzierten Modus — letztere allerdings
        # nur über die API, ihre Oberfläche (fb-assignment-club-index) ruft
        # diesen Endpunkt nicht auf. Der alte Kommentar hier nannte die RSK als
        # einzige Empfängerin, was die Reichweite genau verkehrt herum angab.
        telefonnummer: r.telefonnummer
      }
    end

    def game_stub(g)
      return nil unless g
      {
        id: g.id,
        game_number: g.game_number,
        date: g.game_day.date,
        home_team: g.home_team&.name,
        guest_team: g.guest_team&.name,
        league: g.league&.name,
        league_category_id: g.league&.league_category_id,
        season_id: g.game_day.league&.season_id,
        arena: g.game_day.arena&.name,
        arena_postcode: g.game_day.arena&.postcode,
        arena_city: g.game_day.arena&.city,
        club: g.game_day.club&.name,
        result: g.result_string
      }
    end
  end
end
