require 'test_helper'

# Eine Freigabe über das Spielerprofil (`add_additional_club`) schrieb nur nach
# players.clubs. Die Übersicht „Transferanträge" liest transfer_requests -- eine
# so erteilte Freigabe war dort nie zu sehen, obwohl sie fachlich dieselbe ist
# wie die über den Antragsweg erteilte (`TransferRequest#execute_release!`
# schreibt genau denselben clubs-Eintrag, führt aber einen Vorgang mit).
class PlayersReleaseTransferRequestTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    create(:setting, current_season_id: '18')
    @go = create(:game_operation, state_association_id: create(:state_association).id)
    @home_club = create(:club, game_operation: @go)
    @target = create(:club, game_operation: @go)
    @player = create(:player, clubs: [{ 'club_id' => @home_club.id, 'home_club' => true }])
    @admin = create(:user, :admin)
  end

  test 'Freigabe über das Spielerprofil legt einen abgeschlossenen Vorgang an' do
    login_as(@admin)

    assert_difference -> { TransferRequest.count }, 1 do
      freigabe_erteilen(@target)
    end
    assert_response :success

    tr = TransferRequest.last
    assert_equal @player.id, tr.player_id
    assert_equal @target.id, tr.requesting_club_id
    assert_equal @home_club.id, tr.former_club_id, 'abgebend ist der Heimatverein'
    assert_equal 'release', tr.request_type
    assert_equal 'approved', tr.status
    assert tr.direct, 'ohne Antragsweg erteilt, also wie die Direktzuweisung gekennzeichnet'
    assert_equal @admin.id, tr.created_by
    assert_equal @admin.id, tr.approved_by_lv_user_id
    assert_not_nil tr.lv_approved_at
    assert_equal 18, tr.season_id
    assert_nil tr.player_confirmation_token_digest,
               'der Bestätigungslink gehört zu einem laufenden Antrag'
    assert_nil tr.approved_by_club_user_id,
               'einen Freigabeschritt des abgebenden Vereins hat es nicht gegeben'
  end

  test 'die Freigabe steht danach in der Übersicht der Transferanträge' do
    login_as(@admin)
    freigabe_erteilen(@target)

    get '/api/v2/admin/transfer_requests.json'

    assert_response :success
    eintrag = JSON.parse(response.body).find { |r| r['player']['id'] == @player.id }
    assert eintrag, 'die erteilte Freigabe fehlt in der Übersicht'
    assert_equal 'release', eintrag['request_type']
    assert_equal 'approved', eintrag['status']
    assert_equal @target.id, eintrag['requesting_club']['id']
  end

  # Der abgebende Verein ist Pflichtspalte des Vorgangs. Ohne gültige
  # Heimat-Zugehörigkeit gibt es keinen -- die Freigabe selbst darf daran nicht
  # scheitern, sonst nähme die Änderung genau den Altbestandsprofilen, die diese
  # Lücke haben, den einzigen Weg zu einer Freigabe (der Antragsweg weist sie
  # bereits ab).
  test 'ohne Heimatverein bleibt die Freigabe bestehen, nur ohne Vorgang' do
    ohne_heimat = create(:player, clubs: [])
    login_as(@admin)

    assert_no_difference -> { TransferRequest.count } do
      post "/api/v2/admin/players/#{ohne_heimat.id}/add_additional_club", params: { club_id: @target.id }
    end

    assert_response :success
    assert_includes ohne_heimat.reload.clubs.map { |c| c['club_id'] }, @target.id
  end

  # Gegenprobe zur Transaktion: Ein abgewiesener Aufruf darf weder Zugehörigkeit
  # noch Vorgang hinterlassen.
  test 'abgewiesene Freigabe legt keinen Vorgang an' do
    deaktiviert = create(:club, game_operation: @go, deactivated_at: Time.current)
    login_as(@admin)

    assert_no_difference -> { TransferRequest.count } do
      freigabe_erteilen(deaktiviert)
    end

    assert_response :unprocessable_entity
  end

  # Die Freigabe ueber das Profil landete auf `approved` -- in der Uebersicht
  # „Genehmigt" -- ohne dass eine einzige Zeile rausgegangen waere. Der Weg
  # ueber den Antrag verschickt an genau dieser Stelle `transfer_completed`, und
  # fachlich ist beides dieselbe Freigabe.
  #
  # Verteiler wie am Antragsweg: beide Vereine, der Spieler und der
  # Landesverband des abgebenden Vereins. Der aufnehmende Verein darf den
  # Spieler ab jetzt einsetzen, der abgebende behaelt ihn und muss es wissen.
  test 'die im Profil erteilte Freigabe wird allen Beteiligten mitgeteilt' do
    @target.update!(contact_email: 'zweitverein@example.org')
    @home_club.update!(contact_email: 'heimatverein@example.org')
    @home_club.state_association.update!(sbk_email: 'sbk@example.org')
    @player.update!(email: 'spieler@example.com')
    login_as(@admin)
    ActionMailer::Base.deliveries.clear

    perform_enqueued_jobs do
      freigabe_erteilen(@target)
    end
    assert_response :success

    # Zwei Sendungen: Die private Adresse der Person steht in keinem gemeinsamen
    # Verteiler mit den Vereins- und Verbandspostfaechern. Ausgewaehlt wird ueber
    # den Empfaenger und nicht ueber die Position -- `deliveries.last` haette
    # sonst stillschweigend nur die zweite Haelfte geprueft.
    an_person = ActionMailer::Base.deliveries.find { |mail| mail.to == ['spieler@example.com'] }
    an_stellen = ActionMailer::Base.deliveries.find { |mail| mail.to.include?('zweitverein@example.org') }

    assert_not_nil an_person, 'die Person muss die erteilte Freigabe erfahren'
    assert_not_nil an_stellen, 'Vereine und Landesverband muessen die Freigabe erfahren'

    ['zweitverein@example.org', 'heimatverein@example.org', 'sbk@example.org'].each do |adresse|
      assert_includes an_stellen.to, adresse
    end
    assert_not_includes an_stellen.to, 'spieler@example.com'

    [an_person, an_stellen].each do |mail|
      assert_includes mail.subject, 'Spielerfreigabe erteilt'
    end
  end

  # Ohne Heimat-Zugehoerigkeit gibt es keinen Vorgang (Altbestand, siehe oben) --
  # und damit auch keinen abgebenden Verein, den die Nachricht benennen koennte.
  # Die Freigabe selbst bleibt bestehen, sie ist der Zweck; ein 500 an dieser
  # Stelle naehme genau den Profilen den einzigen Weg zu einer Freigabe, die
  # diese Luecke haben.
  test 'ohne Vorgang bleibt die Freigabe stumm, aber wirksam' do
    ohne_heimat = create(:player, clubs: [])
    @target.update!(contact_email: 'zweitverein@example.org')
    login_as(@admin)
    ActionMailer::Base.deliveries.clear

    perform_enqueued_jobs do
      post "/api/v2/admin/players/#{ohne_heimat.id}/add_additional_club", params: { club_id: @target.id }
    end

    assert_response :success
    assert_includes ohne_heimat.reload.clubs.map { |c| c['club_id'] }, @target.id
    assert_empty ActionMailer::Base.deliveries
  end

  # Gegenprobe zur Reihenfolge: Die Nachricht haengt hinter dem Commit. Ein
  # abgewiesener Aufruf darf keine Freigabe verkuenden, die nicht erteilt wurde.
  test 'eine abgewiesene Freigabe verschickt keine Nachricht' do
    deaktiviert = create(:club, game_operation: @go, deactivated_at: Time.current,
                                contact_email: 'aufgeloest@example.org')
    login_as(@admin)
    ActionMailer::Base.deliveries.clear

    perform_enqueued_jobs do
      freigabe_erteilen(deaktiviert)
    end

    assert_response :unprocessable_entity
    assert_empty ActionMailer::Base.deliveries
  end

  test 'wird die Freigabe im Spielerprofil beendet, wird der Vorgang widerrufen' do
    login_as(@admin)
    freigabe_erteilen(@target)
    tr = TransferRequest.last

    freigabe_beenden(@target, valid_until_of(@target))

    assert_response :success
    tr.reload
    assert_equal 'revoked', tr.status
    assert_equal @admin.id, tr.revoked_by
    assert_not_nil tr.revoked_at
    assert_equal 'Freigabe im Spielerprofil beendet', tr.revocation_reason
  end

  # Auch dieser Weg beendet die Zweitmitgliedschaft -- der Verein darf den
  # Spieler nicht mehr einsetzen und erfuhr es bisher ueber keinen Kanal.
  #
  # Die Nachricht darf dabei nur behaupten, was hier passiert: Anders als
  # `TransferRequest#revoke_release!` entwertet dieser Weg die Lizenzen des
  # aufnehmenden Vereins bewusst NICHT.
  test 'das Beenden im Spielerprofil benachrichtigt die betroffene Seite' do
    login_as(@admin)
    freigabe_erteilen(@target)
    @target.update!(contact_email: 'zweitverein@example.org')
    ActionMailer::Base.deliveries.clear

    perform_enqueued_jobs do
      freigabe_beenden(@target, valid_until_of(@target))
    end
    assert_response :success

    mail = ActionMailer::Base.deliveries.last
    assert_not_nil mail, 'der freigegebene Verein wird benachrichtigt'
    assert_includes mail.to, 'zweitverein@example.org'
    assert_includes mail.subject, 'zurueckgezogen'
    assert_not_includes mail.body.decoded, 'zurückgezogen“ gesetzt',
                        'dieser Weg entwertet keine Lizenzen und darf es nicht behaupten'
  end

  # Gegenprobe zur Transaktion: Scheitert das Speichern, darf keine Nachricht
  # zu einem Widerruf rausgehen, den es nicht gibt.
  test 'ein folgenloser Aufruf verschickt keine Nachricht' do
    login_as(@admin)
    freigabe_erteilen(@target)
    ActionMailer::Base.deliveries.clear

    perform_enqueued_jobs do
      freigabe_beenden(@target, '2030-01-01T00:00:00.000+01:00')
    end

    assert_empty ActionMailer::Base.deliveries
  end

  # `remove_additional_club` stempelt nur Einträge, deren `valid_until` mit dem
  # mitgeschickten Wert übereinstimmt. Passt es nicht, endet nichts -- und dann
  # darf auch nichts widerrufen werden.
  test 'ein folgenloser Aufruf widerruft keinen Vorgang' do
    login_as(@admin)
    freigabe_erteilen(@target)
    tr = TransferRequest.last

    freigabe_beenden(@target, '2030-01-01T00:00:00.000+01:00')

    assert_response :success
    assert_equal 'approved', tr.reload.status
  end

  # Der Widerruf muss GENAU die beendete Freigabe treffen. Eine regulaer am
  # Stichtag ausgelaufene Freigabe an denselben Verein bleibt bewusst auf
  # `approved` stehen -- der Widerruf darf sie nicht erwischen. Das ist nicht
  # bloss Anzeige: `League.license_release_dates` liest `release`+`approved` und
  # speist damit die Spalte „Freigabedatum" der Lizenzliste je Saison.
  test 'der Widerruf trifft nicht die Freigabe einer frueheren Saison' do
    alt = TransferRequest.create!(
      player_id: @player.id, requesting_club_id: @target.id, former_club_id: @home_club.id,
      status: 'approved', request_type: 'release', created_by: @admin.id,
      approved_by_lv_user_id: @admin.id, lv_approved_at: 14.months.ago, season_id: 17
    )

    login_as(@admin)
    freigabe_erteilen(@target)
    neu = TransferRequest.last
    assert_not_equal alt.id, neu.id, 'Vorbedingung: es sind zwei Vorgaenge'

    freigabe_beenden(@target, valid_until_of(@target))

    assert_response :success
    assert_equal 'revoked', neu.reload.status
    assert_equal 'approved', alt.reload.status,
                 'die Freigabe der frueheren Saison bleibt unberuehrt'
  end

  # Und wenn es zur beendeten Freigabe gar keinen Vorgang gibt (vor api#572
  # erteilt, vom Datenlauf uebersprungen), wird lieber nichts widerrufen als das
  # Falsche: Der alte Vorgang bleibt stehen, das ist der Zustand von vorher.
  test 'ohne passenden Vorgang wird nichts widerrufen' do
    alt = TransferRequest.create!(
      player_id: @player.id, requesting_club_id: @target.id, former_club_id: @home_club.id,
      status: 'approved', request_type: 'release', created_by: @admin.id,
      approved_by_lv_user_id: @admin.id, lv_approved_at: 14.months.ago, season_id: 17
    )
    # Freigabe von Hand, ohne Vorgang -- so sieht der Altbestand aus.
    @player.clubs += [{ 'club_id' => @target.id, 'home_club' => false, 'created_by' => @admin.id,
                        'created_at' => 2.days.ago.iso8601,
                        'valid_until' => 1.year.from_now.iso8601 }]
    @player.save!(validate: false)

    login_as(@admin)
    freigabe_beenden(@target, valid_until_of(@target))

    assert_response :success
    assert_equal 'approved', alt.reload.status
  end

  # Die Vorgangszeile ist die Zugabe, nicht der Zweck: Eine fehlende
  # Saison-Konfiguration darf die Freigabe nicht scheitern lassen.
  # `transfer_requests.season_id` ist NOT NULL ohne Validierung, ein nil kaeme
  # sonst als 500 heraus und rollte die Zugehoerigkeit mit zurueck.
  test 'ohne laufende Saison bleibt die Freigabe bestehen, nur ohne Vorgang' do
    Setting.stub(:current_season_id, nil) do
      login_as(@admin)
      assert_no_difference -> { TransferRequest.count } do
        freigabe_erteilen(@target)
      end
    end

    assert_response :success
    assert_includes @player.reload.clubs.map { |c| c['club_id'] }, @target.id
  end

  # Die eigentliche Nutzenaussage, bis in die Lizenzliste geprueft:
  # `League.license_release_dates` liest genau `release`+`approved` und fuellt
  # damit die Spalte „Freigabedatum". Vor api#572 blieb sie fuer eine im Profil
  # erteilte Freigabe leer, obwohl die Freigabe vorlag.
  test 'die Freigabe fuellt das Freigabedatum in der Lizenzliste' do
    liga = create(:league, :current_season)
    mannschaft = create(:team, league: liga, club: @target)
    @player.licenses = [{ 'id' => Digest::UUID.uuid_v4, 'team_id' => mannschaft.id,
                          'season_id' => liga.season_id,
                          'history' => [{ 'license_status_id' => License::APPROVED,
                                          'created_at' => 1.month.ago.iso8601 }] }]
    @player.save!(validate: false)

    assert_nil freigabedatum(liga), 'Vorbedingung: ohne Freigabe steht dort nichts'

    login_as(@admin)
    freigabe_erteilen(@target)

    assert_response :success
    assert_not_nil freigabedatum(liga), 'die im Profil erteilte Freigabe muss die Spalte fuellen'
    assert_in_delta Time.current.to_i, freigabedatum(liga).to_i, 60
  end

  # Freigaben an verschiedene Vereine stehen nebeneinander (Spielgemeinschaft).
  # Das Beenden der einen darf die andere nicht anfassen -- der Widerruf filtert
  # nach dem aufnehmenden Verein.
  test 'das Beenden einer Freigabe laesst die Freigabe an einen anderen Verein stehen' do
    zweiter = create(:club, game_operation: @go)
    login_as(@admin)
    freigabe_erteilen(@target)
    erste = TransferRequest.last
    freigabe_erteilen(zweiter)
    zweite = TransferRequest.last
    assert_not_equal erste.id, zweite.id

    freigabe_beenden(@target, valid_until_of(@target))

    assert_response :success
    assert_equal 'revoked', erste.reload.status
    assert_equal 'approved', zweite.reload.status
  end

  # Erteilen, beenden, am selben Tag erneut erteilen. Der zweite Widerruf muss
  # den ZWEITEN Vorgang treffen; der erste ist bereits widerrufen und faellt
  # ueber den Status-Filter heraus.
  test 'nach erneutem Erteilen trifft der Widerruf den neuen Vorgang' do
    login_as(@admin)
    freigabe_erteilen(@target)
    erste = TransferRequest.last
    freigabe_beenden(@target, valid_until_of(@target))
    assert_equal 'revoked', erste.reload.status

    freigabe_erteilen(@target)
    zweite = TransferRequest.last
    assert_not_equal erste.id, zweite.id, 'Vorbedingung: eine zweite Freigabe ist moeglich'

    freigabe_beenden(@target, valid_until_of(@target))

    assert_response :success
    assert_equal 'revoked', zweite.reload.status
    assert_equal @admin.id, erste.reload.revoked_by, 'der erste Vorgang bleibt, wie er war'
  end

  # Eine Freigabe aus dem ANTRAGSWEG, im Profil beendet. Bis api#572 blieb ihr
  # Vorgang dabei auf `approved` stehen. Der Widerruf laeuft bewusst nicht ueber
  # TransferRequest#revoke_release!: Der entwertet zusaetzlich die Lizenzen des
  # aufnehmenden Vereins, und was dieser Knopf tut, sollte sich nicht aendern.
  test 'eine Freigabe aus dem Antragsweg wird im Profil widerrufen, ohne Lizenzen zu entwerten' do
    mannschaft = create(:team, league: create(:league, :current_season), club: @target)
    @player.update!(email: 'spieler@example.com')
    tr = TransferRequest.create!(
      player_id: @player.id, requesting_club_id: @target.id, former_club_id: @home_club.id,
      status: 'pending_lv', request_type: 'release', created_by: @admin.id, season_id: 18
    )
    tr.execute_release!(@admin.id)
    assert_equal 'approved', tr.reload.status

    @player.reload
    @player.licenses = [{ 'id' => Digest::UUID.uuid_v4, 'team_id' => mannschaft.id,
                          'season_id' => '18',
                          'history' => [{ 'license_status_id' => License::APPROVED,
                                          'created_at' => 1.day.ago.iso8601 }] }]
    @player.save!(validate: false)

    login_as(@admin)
    freigabe_beenden(@target, valid_until_of(@target))

    assert_response :success
    assert_equal 'revoked', tr.reload.status, 'der Vorgang des Antragswegs wird mitgefuehrt'
    letzter_status = @player.reload.licenses.first['history'].last['license_status_id'].to_i
    assert_equal License::APPROVED, letzter_status,
                 'die Lizenz bleibt unberuehrt -- dieser Knopf entwertet keine Lizenzen'
  end

  private

  # Das Freigabedatum, wie die Lizenzliste der Liga es ausweist.
  def freigabedatum(liga)
    eintrag = liga.reload.licenses.first
    eintrag[:players].find { |p| p[:id] == @player.id }&.dig(:team_license, :released_at)
  end

  def freigabe_erteilen(club)
    post "/api/v2/admin/players/#{@player.id}/add_additional_club", params: { club_id: club.id }
  end

  def freigabe_beenden(club, valid_until)
    post "/api/v2/admin/players/#{@player.id}/remove_additional_club",
         params: { club_id: club.id, valid_until: }
  end

  # Das Enddatum der noch LAUFENDEN Freigabe. `find` ohne diese Bedingung traefe
  # nach einem Beenden-und-neu-Erteilen den alten, bereits beendeten Eintrag --
  # der Aufruf bliebe folgenlos und der Test gruen aus dem falschen Grund.
  def valid_until_of(club)
    # membership_running?: Liegt das formale Ende der laufenden Saison schon
    # zurück, läuft die Freigabe bis zum Saisonwechsel weiter (Festlegung
    # 23.12.2026).
    eintrag = @player.reload.clubs.select do |c|
      c['club_id'] == club.id && !c['home_club'] && c['valid_until'].present? && Player.membership_running?(c)
    end.last
    assert eintrag, "keine laufende Freigabe an Verein #{club.id}"
    eintrag['valid_until']
  end

  def login_as(user)
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' }, as: :json
    assert_response :success
  end
end
