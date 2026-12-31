class RefereeGameDayConfirmationsController < ApplicationController
  include GameDayConfirmationComment

  before_action :authenticate_user
  before_action :require_referee_account

  # Vorgabe; maßgeblich ist `referee_auto_confirm_hours` aus den Fristen (#1062 Teil B).
  AUTO_CONFIRM_HOURS = 48

  # Kontaktdaten der Mit-Angesetzten gibt es zur Absprache vor dem Spiel. Nach
  # dem Spieltag bleibt der Eintrag noch einen Tag sichtbar (Rückfragen zum
  # Spielbericht), danach nur noch die Namen.
  CONTACT_DAYS_AFTER_GAME_DAY = 1

  # GET /api/v2/referee/game_days
  def index
    # Schritt 1: gefilterte Spieltag-IDs über den Assignment-Join ermitteln.
    # Getrennt von der Präsentations-Query, da SELECT DISTINCT + ORDER BY auf
    # einer nicht-selektierten Spalte (game_days.date) in Postgres scheitert.
    # Coach/Beobachter zählt mit: Auch er ist am Spieltag angesetzt und braucht
    # die Spielinformationen des Ansetzers – abgeben muss die
    # Spieltagsbestätigung aber allein das Gespann (siehe game_day_json).
    game_day_ids = GameDay
                   .joins(games: :referee_assignment)
                   .where(
                     'referee_assignments.status = :status AND (referee_assignments.referee1_id = :id ' \
                     'OR referee_assignments.referee2_id = :id OR referee_assignments.coach_id = :id)',
                     status: 'published', id: @referee.id
                   )
                   .where("TO_DATE(game_days.date, 'YYYY-MM-DD') >= ?", 60.days.ago.to_date)
                   .distinct
                   .pluck(:id)

    game_days = GameDay
                .where(id: game_day_ids)
                .includes(
                  :arena, :club,
                  games: [:home_team, :guest_team, { referee_assignment: %i[referee1 referee2 coach] }],
                  league: { game_operation: { state_association: :checklist_items } }
                )
                .order('game_days.date DESC')
                .to_a
    @obsolete_game_ids = GameSeries.obsolete_game_ids(game_days.flat_map(&:games))

    confirmations = GameDayRefereeConfirmation
                    .where(game_day_id: game_day_ids)
                    .group_by(&:game_day_id)

    render json: game_days.filter_map { |gd| game_day_json(gd, confirmations[gd.id] || []) }
  end

  # POST /api/v2/referee/game_days/:game_day_id/confirm
  def confirm
    game_day = GameDay.find(params[:game_day_id])

    unless assigned_and_published?(game_day)
      return render json: { error: 'Nicht berechtigt' }, status: :forbidden
    end

    # Idempotent: bereits abgegebene Bewertung unverändert zurückgeben, bevor
    # weitere Vorbedingungen (Checkliste/Zeitfenster) greifen.
    existing = GameDayRefereeConfirmation.find_by(game_day: game_day, referee: @referee)
    return render json: confirmation_payload(existing) if existing

    items = checklist_items_for(game_day)
    if items.empty?
      return render json: { error: 'Für diesen Spieltag sind keine Fragen für den Spieltagsbericht hinterlegt.' },
                    status: :unprocessable_entity
    end

    # properly_conducted muss explizit als Boolean angegeben werden – sonst würde
    # eine Meldung mit fehlendem Flag still als "ordnungsgemäß" gespeichert.
    properly = params[:properly_conducted]
    unless [true, false].include?(properly)
      return render json: { error: 'Angabe ordnungsgemäß (true/false) erforderlich.' },
                    status: :unprocessable_entity
    end

    threshold = last_game_start(game_day)
    if threshold && Time.current < threshold
      return render json: { error: 'Bewertung erst ab Beginn des letzten Spiels möglich.' },
                    status: :unprocessable_entity
    end

    if auto_confirmed?(game_day)
      return render json: { error: 'Spieltag wurde automatisch bestätigt', auto_confirmed: true },
                    status: :unprocessable_entity
    end

    # Bei "nicht ordnungsgemäß" muss die Checkliste vollständig mit Ja/Nein beantwortet sein.
    answers = []
    unless properly
      answers = normalize_answers(params[:answers], items)
      if answers.nil?
        return render json: { error: 'Bitte alle Fragen des Spieltagsberichts mit Ja/Nein beantworten.' },
                      status: :unprocessable_entity
      end
    end

    comment, comment_error = confirmation_comment(properly)
    return render json: { error: comment_error }, status: :unprocessable_entity if comment_error

    confirmation = GameDayRefereeConfirmation.create!(
      game_day: game_day,
      referee: @referee,
      confirmed_at: Time.current,
      properly_conducted: properly,
      checklist_answers: answers,
      comment: comment
    )

    notify_sbk_of_veto(game_day, confirmation) unless properly

    render json: confirmation_payload(confirmation), status: :created
  rescue ActiveRecord::RecordNotFound
    head :not_found
  rescue ActiveRecord::RecordNotUnique
    existing = GameDayRefereeConfirmation.find_by(game_day: game_day, referee: @referee)
    render json: confirmation_payload(existing) if existing
  end

  private

  def require_referee_account
    @referee = current_user.referee
    return render json: { error: 'Kein Schiedsrichter-Profil verknüpft' }, status: :forbidden if @referee.nil?
  end

  def assigned_and_published?(game_day)
    game_day.games
            .joins(:referee_assignment)
            .where(
              'referee_assignments.status = ? AND (referee_assignments.referee1_id = ? OR referee_assignments.referee2_id = ?)',
              'published', @referee.id, @referee.id
            )
            .exists?
  end

  # Spiele einer entschiedenen Playoff-Serie finden nicht statt (#1010). In
  # #index einmal für alle Spieltage ermittelt, sonst je Spieltag.
  def obsolete_game_ids_for(game_day)
    @obsolete_game_ids || GameSeries.obsolete_game_ids(game_day.games.to_a)
  end

  # Beginn des letzten Spiels eines Spieltags (spätester Anpfiff in Europe/Berlin).
  # Bestätigung ist erst ab diesem Zeitpunkt möglich. nil, wenn keine Startzeit
  # ermittelbar ist (dann keine zeitliche Sperre).
  def last_game_start(game_day)
    return nil if game_day.date.blank?

    tz = ActiveSupport::TimeZone['Europe/Berlin']
    obsolete = obsolete_game_ids_for(game_day)
    game_day.games.filter_map do |g|
      next if g.start_time.blank? || obsolete.include?(g.id)

      tz.parse("#{game_day.date} #{g.start_time}")
    rescue ArgumentError, TypeError
      nil
    end.max
  end

  def auto_confirmed?(game_day)
    return false if game_day.date.blank?

    date = Date.parse(game_day.date)
    date.to_datetime.end_of_day + Setting.deadline_duration('referee_auto_confirm_hours') < Time.current
  rescue ArgumentError, TypeError => e
    Rails.logger.error(
      "[RefereeGameDayConfirmations] auto_confirmed? failed for game_day_id=#{game_day.id} " \
      "date=#{game_day.date.inspect}: #{e.class}: #{e.message}"
    )
    false
  end

  # Spieltagsbericht des LV der Liga/des Sportverbunds (nicht des Ausrichtervereins).
  def checklist_items_for(game_day)
    game_day.league&.game_operation&.state_association&.checklist_items&.to_a || []
  end

  # Normalisiert die eingereichten Antworten gegen die Checklisten-Items.
  # nil, wenn nicht jede Frage eindeutig mit true/false beantwortet wurde.
  def normalize_answers(raw, items)
    return nil unless raw.respond_to?(:each)

    by_id = {}
    raw.each do |a|
      id = (a[:item_id] || a['item_id']).to_i
      by_id[id] = a.key?(:answer) ? a[:answer] : a['answer']
    end

    answers = items.map do |item|
      { 'item_id' => item.id, 'question' => item.question, 'answer' => by_id[item.id] }
    end
    return nil unless answers.all? { |a| [true, false].include?(a['answer']) }

    answers
  end

  def confirmation_payload(confirmation)
    {
      confirmed_at: confirmation.confirmed_at.iso8601,
      properly_conducted: confirmation.properly_conducted,
      checklist_answers: confirmation.checklist_answers,
      comment: confirmation.comment
    }
  end

  # Benachrichtigt die SBK des LV, wenn ein Spieltag als nicht ordnungsgemäß
  # gemeldet wurde. Fehler hier dürfen die Antwort nicht scheitern lassen.
  def notify_sbk_of_veto(game_day, confirmation)
    sa = game_day.league&.game_operation&.state_association
    return if sa&.effective_sbk_email.blank?

    GameDayMailer.referee_checklist_veto(game_day, @referee, confirmation.checklist_answers, sa,
                                         comment: confirmation.comment).deliver_later
  rescue StandardError => e
    Rails.logger.warn("notify_sbk_of_veto failed for game_day_id=#{game_day.id}: #{e.class}: #{e.message}")
  end

  # Angesetzt am Spiel – als Gespann-Mitglied oder als Coach/Beobachter.
  def assigned_official?(assignment)
    officiating?(assignment) || assignment.coach_id == @referee.id
  end

  # Leitet das Spiel selbst (Schiri 1 oder 2), im Unterschied zum Coach.
  def officiating?(assignment)
    assignment.referee1_id == @referee.id || assignment.referee2_id == @referee.id
  end

  # nil, wenn alle eigenen Ansetzungen des Spieltags zu Spielen einer
  # entschiedenen Serie gehören: Dann gibt es nichts zu pfeifen und nichts zu
  # bestätigen (#1010).
  def game_day_json(game_day, day_confirmations)
    obsolete = obsolete_game_ids_for(game_day)
    published_assignments = game_day.games
                                    .reject { |g| obsolete.include?(g.id) }
                                    .filter_map(&:referee_assignment)
                                    .select { |a| a.status == 'published' && assigned_official?(a) }
    return if published_assignments.empty?

    # Als Coach/Beobachter ist man am Spieltag angesetzt, leitet aber kein Spiel:
    # Es gibt keinen Partner und keine Spieltagsbestätigung abzugeben – die
    # bleibt beim Gespann (POST /confirm lässt ohnehin nur Schiri 1/2 zu).
    officiating_assignments = published_assignments.select { |a| officiating?(a) }

    partner_id = officiating_assignments
                 .filter_map { |a| a.referee1_id == @referee.id ? a.referee2_id : a.referee1_id }
                 .compact
                 .first

    # Nur die Spiele auflisten, auf die der Schiri tatsächlich (veröffentlicht)
    # angesetzt ist – nicht alle Spiele des Spieltags. Sonst tauchten z. B.
    # frühere Parallelspiele in derselben Halle fälschlich in „Meine Spieltage" auf.
    assigned_game_ids = published_assignments.map(&:game_id).to_set

    my_confirmation = day_confirmations.find { |c| c.referee_id == @referee.id }
    partner_confirmation = partner_id ? day_confirmations.find { |c| c.referee_id == partner_id } : nil
    auto_conf = auto_confirmed?(game_day)
    items = checklist_items_for(game_day)
    contact_open = contact_window_open?(game_day)

    {
      id: game_day.id,
      date: game_day.date,
      league: game_day.league&.name,
      # league_id + game_operation_slug ermöglichen im Frontend den direkten Link
      # zur (öffentlichen) Spielseite: /:association/:leagueId/spiel/:matchId.
      league_id: game_day.league&.id,
      game_operation_slug: game_day.league&.game_operation&.slug,
      arena: game_day.arena&.name,
      club: game_day.club&.name,
      my_confirmed_at: my_confirmation&.confirmed_at&.iso8601,
      partner_confirmed_at: partner_confirmation&.confirmed_at&.iso8601,
      auto_confirmed: auto_conf,
      # Für den Erklärtext der Maske (Fristen, #1062 Teil B).
      auto_confirm_hours: (Setting.deadline_duration('referee_auto_confirm_hours') / 1.hour).round,
      confirmable_from: last_game_start(game_day)&.iso8601,
      # Nur als Coach/Beobachter angesetzt: Anzeige ohne Bestätigungsteil.
      coach_only: officiating_assignments.empty?,
      # Bestätigung nur nötig, wenn der LV der Liga eine Checkliste hinterlegt hat
      # und man den Spieltag selbst gepfiffen hat.
      checklist_required: items.any? && officiating_assignments.any?,
      checklist_items: items.map { |i| { id: i.id, question: i.question } },
      properly_conducted: my_confirmation&.properly_conducted,
      my_checklist_answers: my_confirmation&.checklist_answers || [],
      # Nur der eigene Text: Die Anmerkung richtet sich an die SBK, das
      # Gespann sieht vom Partner weiterhin nur, ob er widersprochen hat.
      my_comment: my_confirmation&.comment,
      partner_properly_conducted: partner_confirmation&.properly_conducted,
      games: game_day.games
                     .select { |g| assigned_game_ids.include?(g.id) }
                     .sort_by { |g| g.start_time || '' }
                     .map do |g|
               {
                 id: g.id,
                 game_number: g.game_number,
                 start_time: g.start_time,
                 home_team: g.home_team&.name,
                 guest_team: g.guest_team&.name,
                 result: g.result_string,
                 # Zusätzliche Spielinformationen des Ansetzers – nur für das
                 # angesetzte Gespann bzw. den Coach, nie für die Mannschaften.
                 referee_notes: g.referee_notes_visible_to?(@referee) ? g.referee_notes : nil,
                 officials: officials_json(g.referee_assignment, contact_open)
               }
             end
    }
  end

  # Die übrigen am Spiel Angesetzten (Schiri 1/2, Coach) ohne die eigene
  # Person. Der Name steht ohnehin in der Ansetzungsmail; Telefonnummer und
  # E-Mail nur, wenn die jeweilige Person selbst zugestimmt hat
  # (share_contact_with_officials, NULL zählt als Nein), ab der
  # Veröffentlichung bis zum Tag nach dem Spieltag und nur auf Gegenseitigkeit: Wer die eigenen Daten nicht teilt,
  # sieht auch die der anderen nicht. Zweckbindung: Die Nummer wurde für die Ansetzer erhoben, siehe
  # Admin::RefereesController#can_view_contact_data?.
  def officials_json(assignment, contact_open)
    viewer_shares = @referee.share_contact_with_officials == true
    { 'referee1' => assignment.referee1, 'referee2' => assignment.referee2, 'coach' => assignment.coach }
      .filter_map do |role, official|
        next if official.nil? || official.id == @referee.id

        shared = official.share_contact_with_officials == true
        visible = shared && contact_open && viewer_shares
        {
          role: role,
          name: "#{official.vorname} #{official.nachname}",
          contact_shared: shared,
          telefonnummer: visible ? official.telefonnummer.presence : nil,
          email: visible ? official.email.presence : nil
        }
      end
  end

  def contact_window_open?(game_day)
    return false if game_day.date.blank?

    today = Time.current.in_time_zone('Europe/Berlin').to_date
    Date.parse(game_day.date) + CONTACT_DAYS_AFTER_GAME_DAY >= today
  rescue ArgumentError, TypeError
    false
  end
end
