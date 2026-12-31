class GameOperationsController < ApplicationController
  before_action :set_game_operation, only: %i[index_leagues index_clubs admin_upload_banner admin_delete_banner admin_update_banner_link]
  skip_before_action :authenticate_user, except: %i[admin_game_operations admin_upload_banner admin_delete_banner admin_update_banner_link]
  before_action :authenticate_public_request, except: %i[admin_game_operations admin_upload_banner admin_delete_banner admin_update_banner_link]

  # GET /api/v2/game_operations
  def index
    # meta_hash wie in init.json: die rohe Zeile traegt `national` und
    # Zeitstempel, die nicht in oeffentliche Antworten gehoeren.
    @game_operations = GameOperation.includes(:state_association).order(:id)

    expires_in 60.seconds, public: true
    render json: @game_operations.map(&:meta_hash)
  end

  # GET /game_operations/1/leagues
  def index_leagues
    # to_i, damit nur normalisierte Werte in den Cache-Key fließen.
    season_id = params[:season_id].presence&.to_i || Setting.current_season_id

    # Teil der Request-Kette jedes öffentlichen Seitenaufbaus (Ligenliste des
    # Verbands). full_hash lädt Banner/GameOperation-Anhänge mit – ohne Cache
    # bei jedem Aufruf. Kein expliziter Flush: Liga-Stammdaten ändern sich
    # selten, 5 Minuten Verzug sind dort verkraftbar (Admin-Views nutzen die
    # ungecachten admin/-Endpunkte).
    result = Rails.cache.fetch("game_operations/#{@game_operation.id}/leagues/#{season_id}",
                               expires_in: 5.minutes) do
      @game_operation.leagues.where(season_id:).with_full_hash_includes.map(&:full_hash)
    end

    expires_in 60.seconds, public: true
    render json: result
  end

  # GET /game_operations/1/clubs/:season_id
  # Vereine eines Spielbetriebs samt der Teams, die in der angegebenen Saison
  # (Default: aktuelle Saison) im Einsatz sind. Vereine werden aus den tatsächlich
  # gemeldeten Teams abgeleitet (inkl. Spielgemeinschafts-Vereinen über syndicate_clubs),
  # nicht aus der reinen Vereinsregistrierung. Öffentlich (X-Api-Key) – ohne contact_email.
  def index_clubs
    season_id = params[:season_id].presence || Setting.current_season_id

    league_ids = @game_operation.leagues.where(season_id:).select(:id)
    teams = Team.where(league_id: league_ids)
                .includes(:club, logo_attachment: :blob, league: :game_operation)

    teams_by_club_id = Hash.new { |h, k| h[k] = [] }
    teams.each { |team| team.all_club_ids.each { |cid| teams_by_club_id[cid] << team } }

    clubs = Club.where(id: teams_by_club_id.keys)
                .includes(logo_attachment: :blob)
                .order(:name)

    result = clubs.map do |club|
      item = club.public_hash
      item[:teams] = teams_by_club_id[club.id].sort_by(&:name).map(&:full_hash)
      item
    end

    render json: result
  end

  # GET /api/v2/game_operations/by_shortname/:name
  # Gesucht wird ueber `path` (z. B. `fd`, `ost`), nicht ueber `short_name`.
  def by_shortname
    @game_operation = GameOperation.find_by path: params[:name]
    return render json: { error: 'Spielbetrieb nicht gefunden' }, status: :not_found unless @game_operation

    render json: @game_operation.meta_hash
  end

  def admin_game_operations
    go_ids = []

    ph = current_user.permission_hash
    # Rollen additiv: ein Nutzer mit Admin-/SBK-/RSK- *und* VM-Rolle verlor sonst
    # den Spielbetrieb seines Vereins, wenn dieser außerhalb der eigenen
    # Verbands-Berechtigung liegt.
    if ph[:admin]&.include?(0) || ph[:sbk]&.include?(0) || ph[:rsk]&.include?(0)
      go_ids = GameOperation.all.pluck(:id)
    else
      go_ids << ph[:admin] if ph[:admin].present?
      go_ids << ph[:sbk] if ph[:sbk].present?
      # RSK braucht die eigenen Verbünde für die Rollenvergabe in der
      # Benutzerverwaltung (RSK/Ansetzer im eigenen Zuständigkeitsbereich).
      go_ids << ph[:rsk] if ph[:rsk].present?
      go_ids.flatten!

      if ph[:vm].present?
        # Zustaendiger Spielbetrieb der eigenen Vereine plus die Spielbetriebe, in
        # denen sie diese Saison tatsächlich eine Mannschaft haben.
        #
        # Vorher kamen die zusätzlichen Spielbetriebe aus
        # `additional_game_operation_ids`, also aus Gast-Einträgen des
        # Altdaten-Imports 2010–2014, die nie nachgeführt wurden. Damit standen
        # hier Verbände, in denen der Verein seit Jahren nicht mehr spielt.
        go_ids |= Club.where(id: ph[:vm]).map(&:main_game_operation_id).compact
        go_ids |= Team.current_season
                      .where(club_id: ph[:vm])
                      .or(Team.current_season.where('teams.syndicate AND teams.syndicate_clubs && ARRAY[?]::integer[]', ph[:vm]))
                      .joins(:league)
                      .pluck('leagues.game_operation_id')
                      .compact
                      .uniq
      end
    end

    render json: GameOperation.where(id: go_ids).order(:id)
  end

  def admin_upload_banner
    return render json: { message: 'Keine Berechtigung' }, status: :forbidden unless admin?

    return render json: { message: 'Kein Bild angefügt' }, status: :unprocessable_entity unless params[:banner].present?

    if (error = logo_upload_error(params[:banner], square: false, max_size: BANNER_MAX_SIZE))
      return render json: { message: error }, status: :unprocessable_entity
    end

    begin
      @game_operation.banner.attach(params[:banner])
      @game_operation.update!(banner_link_url: params[:banner_link_url].presence)
      flush_init_cache
      render json: { banner_url: @game_operation.banner_url, banner_link_url: @game_operation.banner_link_url }
    rescue StandardError => e
      Rails.logger.error("Banner-Upload fehlgeschlagen (GameOperation #{@game_operation.id}): #{e.class}: #{e.message}")
      render json: { message: 'Banner konnte nicht gespeichert werden.' }, status: :internal_server_error
    end
  end

  def admin_delete_banner
    return render json: { message: 'Keine Berechtigung' }, status: :forbidden unless admin?

    begin
      @game_operation.banner.purge
      flush_init_cache
      render json: { success: true }
    rescue StandardError => e
      Rails.logger.error("Banner-Löschen fehlgeschlagen (GameOperation #{@game_operation.id}): #{e.class}: #{e.message}")
      render json: { message: 'Banner konnte nicht gelöscht werden.' }, status: :internal_server_error
    end
  end

  def admin_update_banner_link
    return render json: { message: 'Keine Berechtigung' }, status: :forbidden unless admin?

    @game_operation.update!(banner_link_url: params[:banner_link_url].presence)
    flush_init_cache
    render json: { banner_link_url: @game_operation.banner_link_url }
  rescue ActiveRecord::RecordInvalid => e
    render json: { message: e.message }, status: :unprocessable_entity
  end

  private

  # Banner und Bannerlink stecken ueber GameOperation#meta_hash in /api/v2/init,
  # das der Endpunkt 30 Minuten zwischenspeichert. Ohne Leerung zeigt die
  # oeffentliche Verbandsseite nach einem Upload noch bis zu eine halbe Stunde
  # das alte Banner -- was in der Maske wie ein fehlgeschlagener Upload aussieht.
  # Dieselbe Leerung wie in Admin::GameOperationsController und
  # Admin::StateAssociationsController (dort schon fuer Banner und Logo).
  def flush_init_cache
    Rails.cache.delete('settings/init')
  end

  # Banner-Verwaltung: globaler Admin (0) oder Admin des konkreten Spielbetriebs.
  def admin?
    admin_go_ids = current_user.permission_hash[:admin].to_a
    admin_go_ids.include?(0) || admin_go_ids.include?(@game_operation.id)
  end

  def set_game_operation
    @game_operation = GameOperation.find(params[:id])
  rescue ActiveRecord::RecordNotFound
    render json: {
      message: "Kein Spielbetrieb mit ID #{params[:id]} gefunden. Erwartet wird die " \
               'GameOperation-ID (klein, z. B. 1), nicht die Liga-ID – ' \
               'Liga-Endpunkte liegen unter /leagues/:id.'
    }, status: :not_found
  end
end
