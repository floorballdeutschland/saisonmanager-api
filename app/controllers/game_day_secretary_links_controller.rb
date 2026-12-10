class GameDaySecretaryLinksController < ApplicationController
  include GameDayLinkAuthorization

  before_action :authenticate_user
  before_action :load_game_day, only: %i[create show]
  before_action :authorize_vm_or_tm!, only: %i[create show]

  # Zeitfenster der Übersicht: ein paar Tage zurück, damit ein Link nach dem
  # Spieltag noch einmal ausgegeben werden kann (Bericht nachtragen, Untergrenze
  # GameDaySecretaryLink::VALIDITY), und weit genug nach vorn für die
  # Vorbereitung. Ein früh erzeugter Link gilt seit GameDayLinkWindow ab
  # 72 Stunden vor dem Spieltag, er ist also auch für die fernen Spieltage der
  # Liste brauchbar.
  LIST_PAST_DAYS = 3
  LIST_FUTURE_DAYS = 60

  # GET /api/v2/user/secretary_game_days
  # Spieltage, für die der/die Angemeldete als Vereins- oder Teammanager:in
  # einen Link erzeugen darf, gruppiert nach Halle und Datum.
  #
  # Bewusst nur der VM/TM-Umfang: Admin und SBK dürfen zwar ebenfalls Links
  # erzeugen (siehe authorize_vm_or_tm!), tun das aber über die
  # Spielplan-Verwaltung. Für sie wäre die Liste sonst der halbe Spielplan.
  def index
    groups = hall_day_groups
    return render json: [] if groups.empty?

    all_game_days = groups.values.flatten
    @obsolete_game_ids = GameSeries.obsolete_game_ids(all_game_days.flat_map(&:games))
    all_ids = all_game_days.map(&:id)
    links_by_game_day = active_links_by_game_day(all_ids)
    overlays_by_game_day = active_overlay_links_by_game_day(all_ids)

    payload = groups.map do |(arena_id, date, _standalone_id), game_days|
      game_days = game_days.reject { |gd| only_obsolete_games?(gd) }
      next if game_days.empty?

      covered = game_days.select { |gd| may_manage_game_day_link?(gd) }
      next if covered.empty?

      hall_day_json(arena_id, date, game_days, covered, links_by_game_day, overlays_by_game_day)
    end.compact

    render json: payload.sort_by { |g| g[:date].to_s }
  end

  # GET /api/v2/user/secretary_game_days/season?season_id=18
  #
  # Alle Spieltage einer Saison, die der eigene Verein ausrichtet, samt
  # Spielen, Wappen und Endstand: der Stoff für den Stapel der
  # YouTube-Thumbnails je Saison (feedback#77). Highlightvideos entstehen oft
  # Tage nach dem Spiel, wenn das Overlay-Token des Spieltags längst abgelaufen
  # ist; deshalb hängt dieser Weg am Benutzerkonto und nicht am Token.
  #
  # Dieselbe Linie wie die Übersicht oben: nur ausgerichtete Spieltage, je
  # Spieltag geprüft über may_manage_game_day_link?. Gestreamt wird aus der
  # eigenen Halle, und genau diese Spiele schneidet der Verein danach.
  #
  # Ein Abruf für die ganze Saison statt einer je Spieltag: Ein Verein mit
  # mehreren Mannschaften richtet leicht zwanzig Spieltage und mehr aus.
  def season
    season_id = (params[:season_id].presence || Setting.current_season_id).to_i
    allowed = permitted_hosted_game_days

    # Die Saisonliste kommt aus den GEPRÜFTEN Spieltagen: Ein Teammanager
    # bekäme sonst Saisons angeboten, in denen er nichts sieht, weil der
    # Verein dort nur mit fremden Mannschaften ausgerichtet hat.
    season_ids = allowed.map { |gd| gd.league.season_id.to_i }.uniq
    # `leagues.season_id` ist Text: als Zeichenkette vergleichen, nie per Range.
    game_days = season_game_days(allowed.select { |gd| gd.league.season_id.to_s == season_id.to_s })

    render json: {
      season_id: season_id,
      seasons: (season_ids | [Setting.current_season_id.to_i]).sort.reverse.map do |id|
        { id: id, name: Setting.season_name(id) || id.to_s }
      end,
      game_days: game_days.map { |gd| thumbnail_game_day_json(gd) }
    }
  end

  # POST /api/v2/user/game_days/:game_day_id/secretary_link
  def create
    game_days = coverable_game_days(@game_day)
    link, raw_token, raw_code = GameDaySecretaryLink.generate!(game_days: game_days, created_by: current_user)

    render json: {
      # Der Code ist das, was weitergegeben wird: Am Spieltisch steht ein
      # Vereinsrechner ohne Benutzerkonto, auf den weder Link noch Postfach
      # kommen -- er wird abgetippt.
      code: raw_code,
      entry_url: "#{FrontendUrl.base}/spielsekretariat",
      # url und token stehen weiter in der Antwort, weil Frontend und API
      # getrennt ausgerollt werden: Bis die neue Oberflaeche steht, ist das
      # hier die einzige Ausgabe. Die Oberflaeche zeigt seit fe#450 nur noch
      # den Code.
      url: "#{FrontendUrl.base}/spielsekretariat?token=#{raw_token}",
      token: raw_token,
      valid_from: link.valid_from&.iso8601,
      expires_at: link.expires_at.iso8601,
      created_by: current_user.fullname,
      # Der angefragte Spieltag, für Abwärtskompatibilität erhalten. Welche
      # Spieltage der Link wirklich abdeckt, steht in game_day_ids.
      game_day_id: @game_day.id,
      game_day_ids: game_days.map(&:id),
      game_days: game_days.map { |gd| game_day_stub(gd) }
    }, status: :created
  rescue ArgumentError
    # coverable_game_days wird leer, wenn dem Spieltag zwischen Rechteprüfung
    # und Auswahl die Grundlage der eigenen Berechtigung abhandenkommt: der
    # Ausrichter (VM) oder die eigenen Spiele (TM). In der Spielplan-Verwaltung
    # ist beides ein normaler Vorgang. Selten, aber ein 500 wäre die falsche
    # Antwort darauf.
    render json: { error: 'Für diesen Spieltag gibt es nichts mehr zu vergeben.' },
           status: :unprocessable_entity
  end

  # GET /api/v2/user/game_days/:game_day_id/secretary_link
  def show
    link = GameDaySecretaryLink.active.covering([@game_day.id]).order(:created_at).last
    if link
      render json: {
        valid_from: link.valid_from&.iso8601,
        expires_at: link.expires_at.iso8601,
        created_by: link.created_by&.fullname,
        game_day_ids: link.covered_game_day_ids
      }
    else
      render json: { active: false }
    end
  end

  private

  def authorize_vm_or_tm!
    return if may_manage_game_day_link?(@game_day)

    render json: { error: 'Nicht berechtigt.' }, status: :forbidden
  end

  # Die Spieltage, die ein Link für `game_day` abdeckt: alle Spieltage derselben
  # Halle am selben Tag, aber nur die, für die der/die Erzeugende berechtigt ist.
  # Ohne diese Prüfung je Spieltag würde eine gemeinsam genutzte Halle einem VM
  # den Spielbericht einer fremden Liga öffnen.
  #
  # `@game_day` ist immer dabei: authorize_vm_or_tm! hat dafür schon bestätigt,
  # und hall_day_siblings enthält self in jedem Zweig.
  def coverable_game_days(game_day)
    game_day.hall_day_siblings
            .includes(:league, games: %i[home_team guest_team])
            .select { |gd| may_manage_game_day_link?(gd) && !only_obsolete_games?(gd) }
  end

  # Spiele einer entschiedenen Playoff-Serie finden nicht statt (#1010): Für sie
  # gibt es keinen Bericht zu führen. In #index einmal für alle Spieltage
  # ermittelt, sonst je Spieltag.
  def games_taking_place(game_day)
    obsolete = @obsolete_game_ids || GameSeries.obsolete_game_ids(game_day.games.to_a)
    game_day.games.reject { |game| obsolete.include?(game.id) }
  end

  # Ein Spieltag, dessen Spiele alle entfallen, braucht keinen Zugang. Ein
  # Spieltag noch ganz ohne Spiele bleibt dagegen wie bisher vergebbar.
  def only_obsolete_games?(game_day)
    game_day.games.any? && games_taking_place(game_day).empty?
  end

  # Spieltage im Zeitfenster, die ein Verein des/der Angemeldeten ausrichtet,
  # samt aller Spieltage derselben Halle am selben Tag – gruppiert nach
  # [arena_id, date, ohne-Halle-Kennung].
  #
  # Spieltage ohne Halle oder ohne verwertbares Datum lassen sich nicht
  # zusammenfassen und bilden je eine eigene Gruppe. Die Spieltag-ID gehört
  # deshalb in den Schlüssel: sonst überschrieben sich zwei solche Spieltage
  # desselben Tages gegenseitig und einer verschwände stumm aus der Übersicht.
  def hall_day_groups
    seeds = seed_game_days
    return {} if seeds.empty?

    keyed, unkeyed = seeds.partition { |gd| gd.arena_id.present? && gd.date.present? }
    groups = sibling_game_days(keyed).group_by { |gd| [gd.arena_id, gd.date, nil] }
    load_with_games(unkeyed).each { |gd| groups[[nil, gd.date, gd.id]] = [gd] }
    groups
  end

  # Spiele der Übersicht samt Ansetzung: game_day_games_json liest daraus die
  # Schiedsrichter und den Coach. Ohne das Vorladen kämen je Spiel bis zu vier
  # Abfragen dazu.
  OVERVIEW_GAME_INCLUDES = [
    :home_team, :guest_team,
    { referee_assignment: %i[referee1 referee2 coach club] }
  ].freeze

  # Die nicht gruppierbaren Spieltage gehen ohne den Umweg über
  # sibling_game_days direkt in die Rechteprüfung. Ihre Spiele, Ligen und
  # Mannschaften gehören deshalb hier geladen: `own_teams` fasst zu jedem Spiel
  # beide Mannschaften als Objekt an, und einzeln nachgeladen sind das zwei
  # Abfragen je Spiel. Gemessen bei vier Spieltagen mit je drei Spielen: 41
  # Abfragen statt 17, und der Abstand wächst mit jedem Spieltag.
  def load_with_games(game_days)
    return [] if game_days.empty?

    GameDay.where(id: game_days.map(&:id))
           .includes(:league, games: OVERVIEW_GAME_INCLUDES)
           .to_a
  end

  # `game_days.date` ist Text. Ein leerer Wert ergibt in TO_DATE eine Datumsangabe
  # vor Christus und fällt damit lautlos aus dem Zeitfenster; alles andere
  # Unpassende (etwa „TBD" oder ein 30. Februar) lässt TO_DATE werfen und reißt
  # die ganze Übersicht mit in einen 500er. Beides ist hier schlecht: Diese Seite
  # ist der einzige Weg des Vereins zum Link.
  #
  # Deshalb erst das Format prüfen und nur wohlgeformte Datumsangaben durch das
  # Fenster schicken. Der Rest kommt durch und landet in der eigenen Gruppe, die
  # hall_day_groups für nicht gruppierbare Spieltage vorsieht.
  DATE_PATTERN = '^\d{4}-\d{2}-\d{2}$'.freeze

  # Schiri-Kontakte nur an Spieltagen mit lesbarem Datum im Listenfenster.
  # seed_game_days lässt Spieltage ohne oder mit kaputtem Datum bewusst durch,
  # damit der Verein den Link erreicht. Die Namen und Adressen eines Gespanns
  # gehören dagegen nicht dauerhaft an einen Altspieltag (Review zu #935).
  def im_listenfenster?(game_day)
    return false unless game_day.date.to_s.match?(/\A\d{4}-\d{2}-\d{2}\z/)

    Date.iso8601(game_day.date.to_s).between?(LIST_PAST_DAYS.days.ago.to_date, LIST_FUTURE_DAYS.days.from_now.to_date)
  rescue Date::Error
    false
  end

  def seed_game_days
    ids = candidate_game_day_ids
    return [] if ids.empty?

    GameDay.where(id: ids)
           .where(
             'game_days.date IS NULL ' \
             "OR game_days.date !~ :pattern " \
             "OR TO_DATE(game_days.date, 'YYYY-MM-DD') BETWEEN :from AND :to",
             pattern: DATE_PATTERN,
             from: LIST_PAST_DAYS.days.ago.to_date,
             to: LIST_FUTURE_DAYS.days.from_now.to_date
           )
           .to_a
  end

  # Nur Spieltage des ausrichtenden Vereins – die Auswärtsspieltage einer
  # eigenen Mannschaft gehören bewusst nicht mehr dazu (Anlass api#551). Am
  # Tisch sitzt der Ausrichter; die Übersicht soll nicht mehr zeigen, als sich
  # vergeben lässt.
  #
  # Nach außen ändert die Vorauswahl nichts: `index` prüft ohnehin je Spieltag
  # nach und lässt eine Gruppe ohne berechtigten Spieltag ganz weg. Sie spart
  # Arbeit, keine Ergebnisse – deshalb hängt an ihr auch kein eigener Test außer
  # dem für die Spielgemeinschaft, wo `all_club_ids` sehr wohl sichtbar wird.
  #
  # Für den Teammanager ist das der Verein seiner Mannschaft(en). Ob dieser
  # Spieltag dann wirklich eine seiner Mannschaften enthält, entscheidet
  # may_manage_game_day_link? je Spieltag – hier wird nur vorausgewählt.
  def candidate_game_day_ids
    club_ids = candidate_club_ids
    return [] if club_ids.empty?

    GameDay.where(club_id: club_ids).pluck(:id)
  end

  def candidate_club_ids
    (vm_club_ids + tm_team_club_ids).uniq
  end

  # Ausgerichtete Spieltage über alle Saisons, auf die der/die Angemeldete
  # Zugriff hat: dieselbe Prüfung je Spieltag wie in der Übersicht. Für den
  # Vereinsmanager entscheidet der Ausrichter allein; die Spiele werden nur
  # für den Teammanager-Zweig nachgeladen (eigene Mannschaft am Spieltag).
  def permitted_hosted_game_days
    club_ids = candidate_club_ids
    return [] if club_ids.empty?

    GameDay.where(club_id: club_ids).joins(:league).includes(:league)
           .to_a
           .select { |gd| may_manage_game_day_link?(gd) }
  end

  TEAM_LOGO_INCLUDES = [{ logo_attachment: :blob }, { club: { logo_attachment: :blob } }].freeze

  def season_game_days(permitted)
    return [] if permitted.empty?

    GameDay.where(id: permitted.map(&:id))
           .includes(:arena, :league,
                     games: { home_team: TEAM_LOGO_INCLUDES, guest_team: TEAM_LOGO_INCLUDES })
           .to_a
           .sort_by { |gd| [gd.date.to_s, gd.id] }
  end

  # Die Form von ThumbnailBatchGameDayWithGames im Frontend.
  def thumbnail_game_day_json(game_day)
    {
      id: game_day.id,
      number: game_day.number,
      date: game_day.date,
      league_id: game_day.league_id,
      league: game_day.league&.name,
      arena: { name: game_day.arena&.name },
      games: game_day.games.sort_by { |g| [g.start_time_sort_key, g.id] }.map { |g| thumbnail_game_json(g) }
    }
  end

  def thumbnail_game_json(game)
    {
      id: game.id,
      game_number: game.game_number,
      start_time: game.start_time,
      home_team_name: game.home_team&.name,
      guest_team_name: game.guest_team&.name,
      # Dieselben Rückfälle wie in Game#meta_hash: ohne Mannschaftswappen das
      # des Vereins.
      home_team_logo: team_logo(game.home_team),
      guest_team_logo: team_logo(game.guest_team),
      ended: game.ended,
      # Nur nach dem Schlusspfiff, das Highlight-Bild trägt den Endstand.
      result: game.ended ? game.result&.slice(:home_goals, :guest_goals, :postfix) : nil
    }
  end

  # Dieselbe Mannschaft spielt eine Saison lang immer wieder; der Pfad wird je
  # Mannschaft nur einmal gebaut.
  def team_logo(team)
    return nil if team.nil?

    @team_logos ||= {}
    @team_logos.fetch(team.id) { @team_logos[team.id] = team.logo_url_fallback }
  end

  # `all_club_ids` statt `club_id`: Eine Spielgemeinschaft richtet auch unter
  # ihrem Partnerverein aus, und dann steht dessen ID am Spieltag.
  def tm_team_club_ids
    return [] if tm_team_ids.empty?

    Team.where(id: tm_team_ids).flat_map(&:all_club_ids).compact.uniq
  end

  def sibling_game_days(game_days)
    pairs = game_days.map { |gd| [gd.arena_id, gd.date] }.uniq
    # Ohne diesen Ausstieg entstünde `where('')`, und das trifft jede Zeile der
    # Tabelle – die Übersicht bekäme dann den kompletten Spielplan vorgelegt.
    return [] if pairs.empty?

    condition = Array.new(pairs.size, '(arena_id = ? AND date = ?)').join(' OR ')
    GameDay.where(condition, *pairs.flatten)
           .includes(:arena, :league, games: OVERVIEW_GAME_INCLUDES)
           .to_a
  end

  def vm_club_ids
    @vm_club_ids ||= Array(permissions[:vm]).map(&:to_i)
  end

  def tm_team_ids
    @tm_team_ids ||= Array(permissions[:tm]).map(&:to_i)
  end

  # Aktive Links je Spieltag. Deckt ein Link mehrere Spieltage ab, taucht er
  # unter jedem auf; je Spieltag gewinnt der zuletzt erzeugte. Nach
  # revoke_coverage_of sollte es je Spieltag ohnehin nur einen geben, die
  # Tie-Break-Regel ist reine Absicherung.
  #
  # `covering` filtert per joins auf die Zuordnungstabelle, `includes` lädt sie
  # getrennt nach – deshalb sieht covered_game_day_ids alle Spieltage. Käme hier
  # ein `references` dazu, würde daraus ein eager_load mit der Filterbedingung,
  # und die Methode lieferte nur noch den gefilterten Ausschnitt.
  def active_links_by_game_day(game_day_ids)
    GameDaySecretaryLink.active
                        .covering(game_day_ids)
                        .includes(:created_by, :game_day_secretary_link_game_days)
                        .order(:created_at)
                        .each_with_object({}) do |link, hash|
      link.covered_game_day_ids.each { |id| hash[id] = link }
    end
  end

  # Aktive Overlay-Zugänge je Spieltag. Anders als der Sekretariatslink gilt ein
  # Overlay-Token für genau einen Spieltag (GameDayOverlayLink), deshalb hier
  # keine Zuordnungstabelle.
  #
  # `order(:created_at)` trotz des eindeutigen Index aus
  # 20260902110000: `index_by` behält bei gleichem Schlüssel den zuletzt
  # gelesenen Eintrag, und wenn diese Reihenfolge doch einmal etwas entscheidet,
  # soll es der zuletzt erzeugte Zugang sein. Dieselbe Absicherung wie oben beim
  # Sekretariatslink, aus demselben Grund: Eine falsche Auskunft darüber, wem
  # ein Zugang gehört, ist schlimmer als gar keine.
  def active_overlay_links_by_game_day(game_day_ids)
    GameDayOverlayLink.active
                      .where(game_day_id: game_day_ids)
                      .includes(:created_by)
                      .order(:created_at)
                      .index_by(&:game_day_id)
  end

  def hall_day_json(arena_id, date, game_days, covered, links_by_game_day, overlays_by_game_day)
    # Nur lesen, wenn über die Halle gruppiert wurde. Ein Spieltag ohne
    # verwertbares Datum landet mit arena_id nil in einer eigenen Gruppe, hätte
    # aber sehr wohl eine Halle – Name ohne ID widerspräche der Zusage, die das
    # Frontend als Union typisiert (beides gesetzt oder keines).
    arena = arena_id && game_days.first&.arena
    link = covered.filter_map { |gd| links_by_game_day[gd.id] }.max_by(&:created_at)

    {
      arena_id: arena_id,
      arena: arena&.name,
      arena_city: arena&.city,
      date: date,
      # Ein Link deckt nur die Spieltage ab, für die der/die Angemeldete
      # berechtigt ist. Weicht das von den Spieltagen der Halle ab, soll das
      # Frontend es benennen können statt stillschweigend weniger zu liefern.
      game_days: covered.map do |gd|
        stub = game_day_stub(gd).merge(overlay_link: overlay_link_json(overlays_by_game_day[gd.id]))
        host_manager_of?(gd) && im_listenfenster?(gd) ? stub.merge(games: game_day_games_json(gd)) : stub
      end,
      other_game_days_in_hall: (game_days - covered).map { |gd| game_day_stub(gd) },
      link: link && {
        valid_from: link.valid_from&.iso8601,
        expires_at: link.expires_at.iso8601,
        created_by: link.created_by&.fullname,
        game_day_ids: link.covered_game_day_ids
      }
    }
  end

  # Nur der Zustand, nie das Token: Der Klartext existiert einmalig in der
  # Antwort auf GameDayOverlayLinksController#create.
  #
  # Steht bewusst nur an den eigenen Spieltagen (`covered`), nicht an
  # `other_game_days_in_hall`: Wer für einen Spieltag keinen Zugang vergeben
  # darf, braucht auch den Namen dessen nicht zu erfahren, der ihn vergeben hat.
  def overlay_link_json(link)
    return nil if link.nil?

    {
      active: true,
      valid_from: link.valid_from&.iso8601,
      expires_at: link.expires_at.iso8601,
      created_by: link.created_by&.fullname
    }
  end

  # Die Spiele eines eigenen Spieltags mit der Schiedsrichteransetzung, damit
  # der Verein die Gespanne einladen kann. Dieselben Personendaten stehen in der
  # Ausrichter-Mail (GameDayMailer#published_referees_to_host), die aber erst
  # rausgeht, wenn alle Spiele des Spieltags veröffentlicht sind, und nur an
  # hinterlegte Vereinsadressen. Gäste stehen in keiner Vereinsliste, für sie
  # ist das der einzige dauerhafte Weg.
  #
  # Nur für VM und TM des Ausrichters (host_manager_of?), nicht über den
  # Admin-/SBK-Zweig von may_manage_game_day_link?: Wer zugleich SBK und VM
  # ist, bekäme sonst die Schiedsrichter fremder Ausrichter derselben Halle.
  # Der Gastverein sieht den Spieltag gar nicht.
  def game_day_games_json(game_day)
    games_taking_place(game_day).sort_by { |g| [g.start_time_sort_key, g.id] }.map do |game|
      {
        id: game.id,
        game_number: game.game_number,
        start_time: game.start_time,
        home_team: game.home_team&.name,
        guest_team: game.guest_team&.name,
        referee_assignment: host_assignment_json(game.referee_assignment)
      }
    end
  end

  # Vor der Veröffentlichung nur der Zustand, ohne Personen: Eine vorläufige
  # Ansetzung plant die Kommission noch um, und die Mail an den Ausrichter geht
  # auch erst mit der Veröffentlichung raus. Telefonnummer und „kurzfristig
  # mobil" bleiben bewusst bei der Ansetzung, die Mail nennt sie auch nicht.
  def host_assignment_json(assignment)
    return nil if assignment.nil?
    return { status: assignment.status } unless assignment.status == 'published'

    {
      status: assignment.status,
      referees: assignment.referees.map { |r| host_referee_json(r) },
      coach: assignment.coach && host_referee_json(assignment.coach),
      club: assignment.club&.name
    }
  end

  def host_referee_json(referee)
    {
      name: "#{referee.vorname} #{referee.nachname}".strip,
      guest: referee.guest?,
      email: referee.email.presence
    }
  end

  def game_day_stub(game_day)
    {
      id: game_day.id,
      number: game_day.number,
      date: game_day.date,
      league: game_day.league&.name,
      league_id: game_day.league_id,
      games_count: games_taking_place(game_day).size
    }
  end
end
