class GameDaysController < ApplicationController
  # GET /game_day_days
  def index
    @game_day_days = GameDay.all

    render json: @game_day_days
  end

  # GET /game_days/1
  def show
    game_day = GameDay.find(params[:id])

    hash = game_day.full_hash

    render json: hash
  end

  # POST /game_days
  def create
    ph = current_user.permission_hash
    game_day = GameDay.new(game_day_params)
    game_operation_id = game_day.league.game_operation_id.to_i

    allowed = if ph[:admin].present? || ph[:sbk].present?
                gos = [ph[:admin], ph[:sbk]].flatten.compact.map(&:to_i)

                gos.include?(0) || gos.include?(game_operation_id)
              else
                false
              end

    game_day.created_by ||= current_user.id

    if allowed
      if game_day.save

        render json: { success: true }, status: :created
      else
        # `errors` als Objekt ist im Frontend nicht darstellbar, dort landet es
        # als "[object Object]" in der Meldung. Der Klartext geht deshalb nach
        # `error` (wie beim Löschen weiter unten), die Struktur zusätzlich nach
        # `errors`, damit eine Maske sie später je Feld zuordnen kann.
        render json: { success: false,
                       error: game_day.errors.full_messages.join(', '),
                       errors: game_day.errors.as_json },
               status: 400
      end
    else
      render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end
  end

  # PATCH /game_days/1
  def update
    ph = current_user.permission_hash
    game_day = GameDay.find(params[:id])
    game_operation_id = game_day.league.game_operation_id.to_i

    allowed = if ph[:admin].present? || ph[:sbk].present?
                gos = [ph[:admin], ph[:sbk]].flatten.compact.map(&:to_i)

                gos.include?(0) || gos.include?(game_operation_id)
              else
                false
              end

    game_day.updated_by = current_user.id

    if allowed
      if game_day.update(game_day_params)
        # Verschieben (Datum) oder Hallenwechsel (arena_id) eines Spieltags
        # benachrichtigt die Beteiligten jeder bereits veröffentlichten
        # Ansetzung an diesem Spieltag. Nur bei echter Änderung (Dirty-Tracking);
        # der Notifier prüft je Spiel selbst, ob eine Ansetzung vorliegt.
        if game_day.saved_change_to_date? || game_day.saved_change_to_arena_id?
          game_day.games.each { |game| GameChangeNotifier.notify(game) }
        end

        # Ein verschobener Spieltag entwertet bereits verschickte Lizenzlisten:
        # Deren Link läuft am Tag nach dem ALTEN Termin ab. Die Marke der
        # Ansetzung löschen, damit der Wochenlauf vor dem neuen Termin frische
        # Links schickt, statt die Ansetzung für erledigt zu halten.
        if game_day.saved_change_to_date?
          RefereeAssignment.where(game_id: game_day.games.select(:id))
                           .update_all(license_lists_notified_at: nil)
        end

        # Neuer Ausrichter, der nicht zu den Mannschaften passt (#921): nur ein
        # Hinweis, ein externer Ausrichter kann gewollt sein.
        warnings = []
        if game_day.saved_change_to_club_id? && game_day.host_matches_teams? == false
          warnings << game_day.host_mismatch_warning
        end

        render json: { success: true, warnings: }
      else
        # `errors` als Objekt ist im Frontend nicht darstellbar, dort landet es
        # als "[object Object]" in der Meldung. Der Klartext geht deshalb nach
        # `error` (wie beim Löschen weiter unten), die Struktur zusätzlich nach
        # `errors`, damit eine Maske sie später je Feld zuordnen kann.
        render json: { success: false,
                       error: game_day.errors.full_messages.join(', '),
                       errors: game_day.errors.as_json },
               status: 400
      end
    else
      render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end
  end

  # DELETE /game_days/1
  def destroy
    ph = current_user.permission_hash
    game_day = GameDay.find(params[:id])
    game_operation_id = game_day.league.game_operation_id.to_i

    allowed = if ph[:admin].present? || ph[:sbk].present?
                gos = [ph[:admin], ph[:sbk]].flatten.compact.map(&:to_i)

                gos.include?(0) || gos.include?(game_operation_id)
              else
                false
              end

    if allowed
      if game_day.deletable?
        game_day.destroy
        render json: { success: true }
      else
        render json: { success: false, error: 'Darf nicht gelöscht werden' }, status: 400
      end
    else
      render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end
  end

  def game_day_params
    params.require(:game_day).permit(:id, :arena_id, :club_id, :date,
                                     :league_id, :number, :stage)
  end
end
