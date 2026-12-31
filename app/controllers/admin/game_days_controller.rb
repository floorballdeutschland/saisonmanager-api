module Admin
  # SBK-Arbeitsansicht „Spieltage": alle Spielberichte im eigenen Spielbetriebs-Scope
  # mit Status, Bearbeitungszeitpunkten, dem an die SBK gerichteten Hinweisfeld
  # (games.record_comment), dem Papierspielberichtsbogen sowie Auffälligkeiten und
  # verknüpften Vorgängen (Berichtsformular, Verfahrensvorschlag, Checkliste).
  class GameDaysController < ApplicationController
    include GameReportReviewScope

    before_action :authorize_sbk_access!

    # Straf-Kategorien, die eine SBK-Prüfung nach sich ziehen. Die Schlüssel sind
    # die Mappings aus Setting.penalties (vgl. Game#empty_score). Auf Wunsch der
    # SBK nur Matchstrafen (inkl. der alten Spielstrafen 1-3); Zeitstrafen, auch
    # die 5- und 10-Minuten-Strafe, sind bewusst nicht dabei.
    MATCH_PENALTY_MAPPINGS = %w[
      penalty_ms_tech penalty_ms_full penalty_ms1 penalty_ms2 penalty_ms3
    ].freeze

    # Obergrenze je Abfrage. Die Liste wird komplett ans Frontend geliefert (dort
    # wird gruppiert und paginiert); ohne Deckel könnte ein globaler Admin ohne
    # Filter die gesamte Saison ziehen.
    MAX_ROWS = 2000

    # Ungültige Filterangabe – wird als 422 mit Klartext beantwortet, statt den
    # Cast-Fehler als 500 aus Postgres durchschlagen zu lassen.
    class FilterError < StandardError; end

    rescue_from FilterError do |e|
      render json: { message: e.message }, status: :unprocessable_entity
    end

    # GET /api/v2/admin/game_days/report_overview
    #
    # Immer nur die laufende Saison: Die Übersicht ist ein Arbeitsmittel für den
    # aktuellen Spielbetrieb, abgeschlossene Saisons werden hier nicht geprüft.
    # Filter: game_operation_id, league_id, date_from, date_to (JJJJ-MM-TT),
    # open_reports=true (nur Spieltage mit mindestens einem offenen Bericht).
    def report_overview
      scope = filtered_scope
      scope = open_reports_scope(scope) if params[:open_reports] == 'true'
      games = scope.limit(MAX_ROWS + 1).to_a
      truncated = games.size > MAX_ROWS
      # Sortiert wird absteigend, damit beim Deckeln die ältesten Spieltage
      # wegfallen und nicht die zuletzt gespielten – genau die will die SBK sehen.
      # Bei open_reports ist es umgekehrt, siehe #open_reports_scope.
      games = games.first(MAX_ROWS) if truncated
      # Spiele einer entschiedenen Playoff-Serie finden nicht statt und sind
      # kein offener Bericht (#1010).
      obsolete = GameSeries.obsolete_game_ids(games)
      games = games.reject { |game| obsolete.include?(game.id) }

      editor_names = editor_names_for(games)
      objections = checklist_objections_for(games)

      render json: {
        truncated:,
        leagues: leagues_in_scope,
        games: games.filter_map { |game| safe_game_row(game, editor_names, objections) }
      }
    end

    private

    # Eine einzelne kaputte Altlast (heterogene JSONB-Spalten, Alt-Importe) darf
    # nicht die komplette Übersicht auf 500 setzen. Die Zeile wird stattdessen
    # als fehlerhaft markiert ausgeliefert und der Fall an Sentry gemeldet.
    def safe_game_row(game, editor_names, objections)
      game_row(game, editor_names, objections)
    rescue StandardError => e
      Sentry.capture_exception(e, extra: { game_id: game.id, endpoint: 'admin/game_days#report_overview' })
      {
        id: game.id,
        game_number: game.game_number,
        game_day_id: game.game_day_id,
        row_error: 'Diese Zeile konnte nicht vollständig geladen werden.'
      }
    end

    def authorize_sbk_access!
      ph = current_user.permission_hash
      return if ph[:admin].present? || ph[:sbk].present?

      render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end

    # Alle Ligen des Zeitraums, unabhaengig von der Ligaauswahl UND von der
    # Zeilendeckelung.
    #
    # Aus den ausgelieferten Zeilen liesse sich die Liste nicht ehrlich bauen:
    # Bei `truncated` faellt der aelteste Bestand weg, und eine Liga, die nur
    # dort vorkommt, stuende dann nicht einmal im Auswahlfeld -- sie waere nicht
    # auszuwaehlen und ihr Fehlen nicht zu erklaeren. Ohne die Ligaauswahl, weil
    # das Feld sonst nach dem ersten Setzen nur noch die eine gewaehlte Liga
    # anboete.
    def leagues_in_scope
      filtered_scope(apply_league: false)
        .reorder(nil)
        .distinct
        .pluck('leagues.id', 'leagues.name')
        .map { |id, name| { id:, name: } }
        .sort_by { |l| l[:name].to_s }
    end

    def filtered_scope(apply_league: true)
      scope = Game.joins(game_day: :league).includes(
        :home_team, :guest_team, :proceeding_proposal,
        { game_scan: :uploaded_by }, { game_referee_report: :uploaded_by },
        { game_protests: { file_attachment: :blob } },
        game_day: [{ league: { game_operation: { state_association: :checklist_items } } }, :arena, :club]
      )

      go_ids = scope_go_ids
      scope = scope.where(leagues: { game_operation_id: go_ids }) if go_ids
      # Fest auf die laufende Saison – bewusst nicht über einen Parameter
      # steuerbar, damit Altsaisons hier gar nicht erst auftauchen können.
      scope = scope.where(leagues: { season_id: Setting.current_season_id })
      if params[:game_operation_id].present?
        scope = scope.where(leagues: { game_operation_id: filter_integer(:game_operation_id) })
      end
      if apply_league && params[:league_id].present?
        scope = scope.where(game_days: { league_id: filter_integer(:league_id) })
      end

      # game_days.date ist eine Textspalte – Vergleiche müssen über TO_DATE laufen.
      # NULLIF fängt die leeren Datumsstrings des Altbestands ab (TO_DATE('') liefert
      # sonst ein BC-Datum, das jeden Von-Filter unterläuft).
      if (from = filter_date(:date_from))
        scope = scope.where("TO_DATE(NULLIF(game_days.date, ''), 'YYYY-MM-DD') >= ?", from)
      end
      if (to = filter_date(:date_to))
        scope = scope.where("TO_DATE(NULLIF(game_days.date, ''), 'YYYY-MM-DD') <= ?", to)
      end

      scope.order(Arel.sql(GAME_ORDER))
    end

    # Nur Spieltage mit mindestens einem offenen Bericht. Ohne diese Eingrenzung
    # griff der Statusfilter der Ansicht erst nach der Deckelung, und die ältesten
    # offenen Berichte fehlten, also gerade die liegen gebliebenen. Geliefert wird
    # der ganze Spieltag, sonst stimmte „3/4 Berichte abgeschlossen“ nicht.
    # Älteste zuerst, damit auch hier nicht sie der Deckelung zum Opfer fallen.
    def open_reports_scope(scope)
      open_days = Game.where("COALESCE(games.game_status, '') NOT IN (?)", UserTasks::CLOSED_REPORT_STATUSES)
                      .select(:game_day_id)
      scope.where(game_day_id: open_days).reorder(Arel.sql(GAME_ORDER.sub('game_days.date DESC', 'game_days.date ASC')))
    end

    # Absteigend nach Spieltag, damit die zuletzt gespielten Spiele oben stehen und
    # beim Deckeln (MAX_ROWS) der alte Bestand wegfällt, nicht der aktuelle.
    #
    # game_number ist Text und enthält auch nicht-numerische Werte („HF1", „FIN",
    # „Pl. 3" in K.-o.-Runden). Ein blanker ::integer-Cast lässt Postgres die ganze
    # Abfrage abbrechen, deshalb wird nur der rein numerische Fall gecastet.
    # start_time ist ebenfalls Text; '' muss wie NULL ans Ende, nicht an den Anfang.
    GAME_ORDER = <<~SQL.squish.freeze
      game_days.date DESC,
      NULLIF(games.start_time, '') ASC NULLS LAST,
      CASE WHEN games.game_number ~ '^[0-9]+$' THEN games.game_number::integer END ASC NULLS LAST
    SQL

    def filter_integer(key)
      value = params[key].to_s
      raise FilterError, "#{key} muss eine Zahl sein." unless value.match?(/\A\d+\z/)

      value.to_i
    end

    # Datumsfilter streng prüfen: ein unvalidierter Wert schlägt sonst als
    # Postgres-Cast-Fehler (500) durch statt als verständliche Meldung.
    def filter_date(key)
      return nil if params[key].blank?

      Date.strptime(params[key], '%Y-%m-%d')
    rescue Date::Error
      raise FilterError, "#{key} muss im Format JJJJ-MM-TT angegeben werden."
    end

    # Namen der zuletzt bearbeitenden Nutzer in einem Query auflösen statt je Zeile.
    # Bearbeiter des Berichts und wer ihn als erledigt markiert hat, in einer
    # Abfrage.
    def editor_names_for(games)
      ids = games.flat_map { |g| [g.record_updated_by, g.report_reviewed_by_user_id] }.compact.uniq
      return {} if ids.empty?

      User.where(id: ids).pluck(:id, :first_name, :last_name)
          .to_h { |id, first, last| [id, [first, last].join(' ').strip] }
    end

    def game_row(game, editor_names, objections)
      game_day = game.game_day
      league = game_day.league
      questions = checklist_questions(game)
      negative = negative_answers(game.checklist_answers, questions)
      veto_negative = negative_answers(game.checklist_veto_answers, questions)
      objection_rows = objection_rows(objections[game.game_day_id], questions)
      last_change_at = GameReportLastChange.for(game, objection_times: objection_rows.pluck(:confirmed_at))

      {
        id: game.id,
        game_number: game.game_number,
        start_time: game.start_time,
        game_day_id: game_day.id,
        game_day_number: game_day.number,
        date: game_day.date,
        league_id: league&.id,
        league_name: league&.name,
        game_operation_slug: league&.game_operation&.slug,
        arena_name: game_day.arena&.name,
        hosting_club_name: game_day.club&.name,
        home_team: game.home_team_name,
        guest_team: game.guest_team_name,
        result_string: game.result_string,

        game_status: game.game_status,
        record_created_at: game.record_created_at,
        record_updated_at: game.record_updated_at,
        record_updated_by_name: editor_names[game.record_updated_by],
        match_record_closed_at: game.match_record_closed_at,

        # Das an die SBK gerichtete Hinweisfeld aus Schritt 3 des Spielberichts.
        record_comment: game.record_comment.presence,

        scan_required: game.state_association&.effective_scan_required || false,
        scan: scan_hash(game, game_day),
        referee_report: referee_report_hash(game),
        proceeding_proposal: proceeding_proposal_hash(game),
        protests: protests_hash(game),
        checklist_negative_count: negative.size,
        checklist_negative_items: negative,
        checklist_veto_submitted_at: game.checklist_veto_submitted_at,
        checklist_veto_negative_count: veto_negative.size,
        checklist_veto_negative_items: veto_negative,
        checklist_objection_count: objection_rows.size,
        checklist_objections: objection_rows,

        # Erledigt-Vermerk der SBK (Admin::GameReportReviewsController). Wer die
        # Zeile sieht, darf sie abhaken; can_review steht trotzdem einzeln da,
        # damit das Frontend den Knopf nicht aus der Rolle ableiten muss.
        can_review: game_operation_in_scope?(league&.game_operation_id),
        report_reviewed_at: game.report_reviewed_at,
        report_reviewed_by_name: editor_names[game.report_reviewed_by_user_id].presence,
        report_review_comment: game.report_review_comment,
        report_changed_since_review: changed_since_review?(game.report_reviewed_at, last_change_at),
        # Das Frontend schickt den Wert beim Abhaken als seen_until zurück. Ist
        # serverseitig inzwischen etwas Neueres da, lehnt der Vermerk mit 409 ab.
        last_change_at:,

        flags: flags(game)
      }
    end

    def scan_hash(game, game_day)
      scan = game.game_scan
      return nil if scan.nil?

      {
        uploaded_at: scan.created_at,
        uploaded_by_name: scan.uploaded_by&.fullname&.strip.presence,
        uploaded_by_email: scan.uploaded_by&.email.presence,
        days_after_game_day: days_after(game_day.date, scan.created_at),
        expired: scan.expires_at <= Time.current
      }
    end

    def referee_report_hash(game)
      report = game.game_referee_report
      report && {
        uploaded_at: report.created_at,
        uploaded_by_name: report.uploaded_by&.fullname&.strip.presence,
        uploaded_by_email: report.uploaded_by&.email.presence
      }
    end

    # Je gewählter Partei (Game#protest_parties) und je vorhandenem Protest
    # einer inzwischen abgewählten Partei eine Zeile (GameProtest.overview_row).
    # „other" ohne Link, der Vorgang läuft manuell. Ohne Protest leer.
    def protests_hash(game)
      by_party = game.game_protests.index_by(&:party)
      parties = (Array(game.protest_parties) | by_party.keys)
                .sort_by { |party| Game::PROTEST_PARTIES.index(party) || 99 }
      return [] if parties.empty?

      parties.map { |party| GameProtest.overview_row(game, party, by_party[party]) }
    end

    def proceeding_proposal_hash(game)
      proposal = game.proceeding_proposal
      proposal && { id: proposal.id, status: proposal.status }
    end

    # Abstand zwischen Spieltag und Upload in Tagen. nil, wenn das Spieltagsdatum
    # fehlt oder unlesbar ist (Altbestand mit leeren/kaputten Datumsstrings).
    #
    # Bewusst strptime statt Date.parse: Date.parse ist nachsichtig und liefert für
    # Bruchstücke wie "31" klaglos ein Datum des laufenden Monats – also eine
    # falsche Tagesdifferenz statt nil. strptime interpretiert das Datum zudem
    # genau wie der TO_DATE-Filter oben.
    def days_after(game_day_date, uploaded_at)
      raw = game_day_date.to_s
      return nil if raw.blank?

      (uploaded_at.to_date - Date.strptime(raw, '%Y-%m-%d')).to_i
    rescue Date::Error
      nil
    end

    # Die verneinten Checklisten-Punkte, jeder mit seinem Fragetext. Die reine
    # Anzahl sagte nur, dass irgendwo „Nein" steht – welcher Punkt es war, musste
    # die SBK im Spielbericht nachschlagen.
    #
    # Die Schreibpfade erzwingen zwar echte Booleans, der JSONB-Altbestand ist
    # aber nicht garantiert ein Array aus Hashes – ohne die Formprüfung würde
    # eine abweichende Form die ganze Übersicht auf 500 setzen.
    #
    # `question` bleibt leer, wenn der Punkt in der Checkliste des Verbandes
    # nicht (mehr) steht: Ein nachträglich gelöschter Punkt hat keinen
    # verlässlichen Text mehr, und der in der Antwort mitgespeicherte taugt
    # dafür nicht (siehe checklist_questions).
    #
    # `item_id` wird mit `Integer(..., 10, exception: false)` gelesen und nicht
    # mit `to_i`: `to_i` wirft bei `true`, `[]` und `{}` einen NoMethodError, und
    # `true` ist über den Schreibweg erreichbar -- `set_checklist_answers`
    # erlaubt `item_id` als Skalar und prüft nur die Antwort, `TrueClass` ist
    # für `permit` ein zulässiger Skalar. Eine einzige solche Antwort hätte die
    # Zeile über safe_game_row auf ihre Kennung zusammenschrumpfen lassen (das
    # Spiel verschwindet aus der Arbeitsansicht der SBK) und bei jedem Aufruf
    # der Übersicht erneut an Sentry gemeldet. Das alte negative_answer_count
    # hat `item_id` nie angefasst, die Formfestigkeit galt also bis hierher.
    #
    # Ein unlesbarer Wert wird zu `nil` und nicht zu `0`: Eine `0` sähe wie eine
    # gültige Kennung aus, und mehrere unlesbare Antworten trügen alle dieselbe.
    #
    # Die Basis steht ausdrücklich auf 10, und der Wert geht als Zeichenkette
    # hinein. Ohne beides liest `Integer` in Basis 0 und legt die
    # Zeichenketten-Schreibweisen von Ruby aus: `"025"` wäre oktal und ergäbe
    # 21, `"09"` wäre ein ungültiges Oktal und ergäbe nil. Bei einem
    # Primärschlüssel ist das kaum zu erreichen, aber es wäre eine stille,
    # falsche Zuordnung zu einer fremden Frage.
    def negative_answers(answers, questions)
      return [] unless answers.is_a?(Array)

      answers.filter_map do |answer|
        next unless answer.is_a?(Hash) && [false, 'false'].include?(answer['answer'])

        item_id = Integer(answer['item_id'].to_s, 10, exception: false)
        { item_id:, question: item_id && questions[item_id] }
      end
    end

    # Ist nach dem Erledigt-Vermerk etwas Neues dazugekommen? Dann gehört die
    # Zeile wieder vor die SBK, auch wenn der Vermerk stehen bleibt. Was als
    # neu zählt, steht in GameReportLastChange.
    def changed_since_review?(reviewed_at, last_change_at)
      reviewed_at.present? && last_change_at.present? && last_change_at > reviewed_at
    end

    # Widersprüche von Gastmannschaften und Schiedsrichtern gegen den
    # Spieltagsbericht des Ausrichters, je Spieltag. Sie kamen bisher nur als
    # Mail bei der SBK an (GameDayMailer#team_checklist_veto und
    # #referee_checklist_veto) und gingen dort zwischen gleich aussehenden
    # Mails unter. Die Mail bleibt, die Arbeitsansicht zeigt sie zusätzlich.
    #
    # Eine Bestätigung gilt für den ganzen Spieltag, nicht für ein Spiel. Sie
    # steht deshalb an jedem Spiel des Spieltags, so fällt sie auch dann auf,
    # wenn die SBK nur eine einzelne Partie aufklappt.
    #
    # Eine Abfrage je Tabelle für alle Zeilen statt einer je Spiel: Bei
    # MAX_ROWS = 2000 wären es sonst bis zu 4000 zusätzliche Abfragen.
    #
    # Nur Name und Zeitpunkt, keine Kontaktdaten: Wer die Mannschaft oder den
    # Schiedsrichter erreichen will, findet das an der gewohnten Stelle.
    def checklist_objections_for(games)
      game_day_ids = games.map(&:game_day_id).uniq
      return {} if game_day_ids.empty?

      teams = GameDayTeamConfirmation.where(game_day_id: game_day_ids, properly_conducted: false)
                                     .includes(:team)
                                     .map do |c|
        { game_day_id: c.game_day_id, kind: 'team', name: c.team&.name, confirmed_at: c.confirmed_at,
          answers: c.checklist_answers, comment: c.comment }
      end
      referees = GameDayRefereeConfirmation.where(game_day_id: game_day_ids, properly_conducted: false)
                                           .includes(:referee)
                                           .map do |c|
        name = [c.referee&.vorname, c.referee&.nachname].compact.join(' ').strip.presence
        { game_day_id: c.game_day_id, kind: 'referee', name:, confirmed_at: c.confirmed_at,
          answers: c.checklist_answers, comment: c.comment }
      end

      (teams + referees).group_by { |o| o[:game_day_id] }
    end

    # Die Fragetexte kommen wie beim Ausrichter-Einspruch aus der Checkliste
    # des Verbandes und nicht aus den gespeicherten Antworten (siehe
    # checklist_questions). `nil` statt Zeitstempel sortiert ans Ende.
    def objection_rows(objections, questions)
      return [] if objections.blank?

      objections.sort_by { |o| [o[:confirmed_at] ? 0 : 1, o[:confirmed_at].to_i] }.map do |o|
        {
          kind: o[:kind],
          name: o[:name],
          confirmed_at: o[:confirmed_at],
          negative_items: negative_answers(o[:answers], questions),
          comment: o[:comment]
        }
      end
    end

    # Fragetexte des Verbandes nach item_id, je Verband einmal aufgelöst.
    #
    # Bewusst nicht der Text aus `games.checklist_answers`: Den übernimmt
    # `GamesController#set_checklist_answers` ungeprüft aus dem Request, ein
    # Ausrichter könnte der SBK darüber beliebigen Text in die Arbeitsansicht
    # schreiben. Der Einspruchsweg und die Mail an die Gastmannschaft lesen ihn
    # aus demselben Grund aus der Datenbank.
    def checklist_questions(game)
      sa = game.state_association
      return {} if sa.nil?

      @checklist_questions ||= {}
      @checklist_questions[sa.id] ||= sa.checklist_items.to_h { |item| [item.id, item.question] }
    end

    def flags(game)
      # Die drei `missing_*` sind Hinweise auf fehlende Nacharbeit, keine
      # Tatsachenaussagen: Zuschauerzahl, Unterschriften und zweiter
      # Schiedsrichter stehen erst am Spieltag fest. Für ein Spiel, das noch
      # aussteht, wären sie zwangsläufig alle gesetzt – die halbe Restsaison
      # trüge dann eine Auffälligkeit, und die Markierung verlöre ihren Wert.
      #
      # Die übrigen Flags bleiben unberührt: protest, forfait, special_event,
      # special_event_string und Strafen kann nur setzen, wer den Bericht
      # führt, ein ausstehendes Spiel trägt sie also ohnehin nicht.
      pending = upcoming?(game)

      {
        protest: game.protest || false,
        forfait: game.forfait.to_i.positive?,
        # Der Haken für sich: Er kann ohne Beschreibung gesetzt sein, wenn die
        # SBK den Bericht trotz fehlender Beschreibung abgeschlossen hat oder
        # bei Altbeständen. Die Übersicht soll beides zeigen.
        special_event: game.special_event || false,
        special_event_string: game.special_event_string.presence,
        severe_penalty_count: severe_penalty_count(game),
        # nil? statt blank?: 0 Zuschauer ist eine gültige Angabe, aber `0.blank?`
        # ist in Rails false – blank? würde die fehlende Angabe also nie melden.
        missing_audience: !pending && game.audience.nil?,
        missing_signatures: !pending && game.missing_signatures.any?,
        missing_referee2: !pending && game.referee2_string.blank?
      }
    end

    # Spiel steht noch aus: nicht begonnen UND der Anpfiff liegt in der Zukunft.
    #
    # Beide Bedingungen zusammen. Nur „nicht begonnen" würde einen liegen
    # gebliebenen Bericht von vorletzter Woche mit ausblenden – genau den, den
    # die SBK sehen muss. Nur „in der Zukunft" würde einen vorab geführten
    # Bericht nicht mehr prüfen.
    #
    # Maßgeblich ist der ANPFIFF, nicht der Kalendertag. Mit dem Kalendertag
    # trüge ab 00:00 jedes Spiel des laufenden Spieltags wieder alle drei
    # Hinweise: Samstagmittag stünden sechzig Partien mit Anpfiff 16:00, 18:00
    # und 20:00 als „Unterschriften fehlen" in der Arbeitsansicht, also genau
    # der Effekt, den diese Prüfung abschaffen soll, nur auf den spielstärksten
    # Tag der Woche verengt.
    #
    # Gerechnet wird in Europe/Berlin (Game#start_date tut das ebenfalls): Der
    # Server läuft in UTC, und `Date.today` hinge dort in den ersten Stunden
    # nach Mitternacht noch am Vortag.
    #
    # Ohne gepflegte Anpfiffzeit bleibt nur der Kalendertag, und dann bewusst
    # `>=`: Wann das Spiel an diesem Tag stattfindet, ist nicht bekannt, also
    # wird bis Tagesende nicht gemahnt. Ohne Datum gilt das Spiel als nicht
    # ausstehend – das ist die sichere Richtung, denn ein Bericht, der zu Recht
    # Nacharbeit braucht, darf nicht wegen eines leeren Feldes unsichtbar sein.
    def upcoming?(game)
      return false unless game.game_status.blank? || game.game_status == 'pregame'

      kickoff = game.start_date
      return kickoff > Time.current if kickoff

      date = game_day_date(game.game_day)
      date.present? && date >= berlin_today
    end

    # Einmal je Request statt einmal je Zeile: Bei MAX_ROWS = 2000 wurde die Zone
    # sonst zweitausendfach aufgelöst, und ein Request über Mitternacht mischte
    # zwei verschiedene „heute".
    def berlin_today
      @berlin_today ||= Time.find_zone!('Europe/Berlin').today
    end

    # game_days.date ist eine Textspalte und im Altbestand auch mal leer oder
    # unlesbar. strptime statt Date.parse aus demselben Grund wie in `days_after`.
    def game_day_date(game_day)
      raw = game_day&.date.to_s
      return nil if raw.blank?

      Date.strptime(raw, '%Y-%m-%d')
    rescue Date::Error
      nil
    end

    # Zählt die Matchstrafen eines Spiels (Flag-Name aus Kompatibilität unverändert).
    #
    # Bevorzugt das ins Event eingefrorene Label (katalogunabhängig) und greift nur
    # für Alt-Ereignisse ohne Label auf den Katalog zurück. Game#penalty_mapping
    # würde dafür je Ereignis `Setting.current` lesen; das geht in Produktion über
    # den Cache-Store, der bei jedem Treffer den kompletten Settings-Datensatz
    # kopiert. Bei bis zu 2000 Spielen mit je etlichen Strafen wäre das der
    # teuerste Teil der Abfrage – daher der Katalog einmal je Request.
    def severe_penalty_count(game)
      events = game.events
      return 0 unless events.is_a?(Array)

      events.count do |event|
        next false unless event.is_a?(Hash)
        next false if event['penalty_id'].blank?

        mapping = event['penalty_mapping'].presence ||
                  penalties_catalog.dig(event['penalty_id'].to_s, 'mapping')
        MATCH_PENALTY_MAPPINGS.include?(mapping.to_s)
      end
    end

    def penalties_catalog
      @penalties_catalog ||= Setting.current.penalties || {}
    end
  end
end
