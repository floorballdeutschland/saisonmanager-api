# Ausgabe des Overlay-Lesetokens eines Vereins (feedback#82), aufgerufen aus
# der Spieltagsuebersicht der Mannschaft. Das Token haengt am Verein der
# Mannschaft und am Spieltag; die Mannschaft muss an diesem Spieltag spielen.
#
# Berechtigt sind, wer die Mannschaft verantwortet (Teammanager der Mannschaft,
# Vereinsmanager ihres Vereins oder eines Vereins ihrer Spielgemeinschaft),
# dazu Admin und die zustaendige SBK. Anders als beim Steuer-Token
# (GameDayLinkAuthorization) also ausdruecklich auch der Gast: Genau fuer ihn
# ist dieser Zugang da, und er gibt nur frei, was ohnehin oeffentlich ist,
# allerdings ohne die Verzoegerung fuer API-Schluessel.
class GameDayOverlayReadLinksController < ApplicationController
  before_action :authenticate_user
  before_action :load_game_day_and_team
  before_action :authorize!

  # POST user/game_days/:game_day_id/teams/:team_id/overlay_read_link
  def create
    link, raw_token = GameDayOverlayReadLink.generate!(game_day: @game_day, club: club, created_by: current_user)

    render json: link_json(link).merge(
      token: raw_token,
      overlay_url: overlay_url(raw_token),
      games: team_games.map do |game|
        {
          id: game.id,
          start_time: game.start_time,
          home_team: game.home_team&.name,
          guest_team: game.guest_team&.name,
          overlay_url: overlay_url(raw_token, game.id),
          live_url: "#{api_base}/public/overlay/live?token=#{raw_token}&game_id=#{game.id}"
        }
      end
    ), status: :created
  rescue ActiveRecord::RecordNotUnique
    # Zwei gleichzeitige Anfragen fuer denselben Verein: Der eindeutige Index
    # laesst nur eine durch. Die andere bekommt einen verstaendlichen Hinweis
    # statt eines Serverfehlers.
    render json: { error: 'Der Zugang wurde gerade gleichzeitig erzeugt. Bitte Status neu laden.' },
           status: :conflict
  end

  # GET user/game_days/:game_day_id/teams/:team_id/overlay_read_link
  # Der Klartext des Tokens geht nur beim Erzeugen heraus.
  def show
    link = GameDayOverlayReadLink.active.find_by(game_day: @game_day, club: club)

    render json: link ? link_json(link) : { active: false }
  end

  # DELETE user/game_days/:game_day_id/teams/:team_id/overlay_read_link
  def destroy
    GameDayOverlayReadLink.where(game_day: @game_day, club: club).destroy_all

    render json: { active: false }
  end

  private

  def load_game_day_and_team
    @game_day = GameDay.find_by(id: params[:game_day_id])
    @team = Team.find_by(id: params[:team_id])
    return render json: { error: 'Spieltag nicht gefunden.' }, status: :not_found if @game_day.nil?
    return render json: { error: 'Mannschaft nicht gefunden.' }, status: :not_found if @team.nil?
    if @team.club.nil?
      return render json: { error: 'Die Mannschaft gehört zu keinem Verein.' }, status: :unprocessable_entity
    end
    return if team_games.any?

    render json: { error: 'Die Mannschaft spielt an diesem Spieltag nicht.' }, status: :unprocessable_entity
  end

  def authorize!
    return if allowed?

    render json: { error: 'Nicht berechtigt.' }, status: :forbidden
  end

  def allowed?
    ph = current_user.permission_hash
    return true if ph[:admin].present?

    go_id = @game_day.league&.game_operation_id
    return true if ph[:sbk].present? && (ph[:sbk].include?(0) || ph[:sbk].include?(go_id))
    return true if Array(ph[:tm]).map(&:to_i).include?(@team.id)

    (Array(ph[:vm]).map(&:to_i) & @team.all_club_ids.compact.map(&:to_i)).any?
  end

  # Der Verein, an dem das Token haengt: der Stammverein der Mannschaft, auch
  # bei einer Spielgemeinschaft. Alle, die fuer Mannschaften dieses Vereins
  # am Spieltag zustaendig sind (auch der VM des Partnervereins einer
  # Spielgemeinschaft und die TM zweier Mannschaften desselben Vereins),
  # teilen sich damit EIN Token: Neu erzeugen oder Zurueckziehen trifft es
  # fuer alle. So gewollt (eines je Verein und Spieltag); die Oberflaeche
  # sagt es dazu.
  def club
    @club ||= @team.club
  end

  # Ohne die Spiele einer entschiedenen Playoff-Serie (#1010): Sie finden nicht
  # statt, ein Team, das nur dort spielte, bekommt keinen Zugang.
  def team_games
    @team_games ||= begin
      games = @game_day.games
                       .where('home_team_id = :t OR guest_team_id = :t', t: @team.id)
                       .includes(:home_team, :guest_team)
                       .order(:start_time)
                       .to_a
      obsolete = GameSeries.obsolete_game_ids(games)
      games.reject { |game| obsolete.include?(game.id) }
    end
  end

  def link_json(link)
    {
      active: true,
      club: club.name,
      valid_from: link.valid_from&.iso8601,
      expires_at: link.expires_at.iso8601,
      created_by: link.created_by&.fullname
    }
  end

  def overlay_url(raw_token, game_id = nil)
    url = "#{FrontendUrl.base}/overlay/index.html?token=#{raw_token}"
    game_id ? "#{url}&game_id=#{game_id}" : url
  end

  def api_base
    "#{FrontendUrl.base}/api/v2"
  end
end
