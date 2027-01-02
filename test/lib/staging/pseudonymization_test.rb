require 'test_helper'
require 'rake'
require Rails.root.join('lib/staging/pseudonymization').to_s

class StagingPseudonymizationTest < ActiveSupport::TestCase
  setup do
    create(:setting)
    @p = Staging::Pseudonymizer.new(salt: 'test-salt')
    @player = create(:player, first_name: 'Anna', last_name: 'Müller', birthdate: '2010-05-17',
                              email: 'anna@web.de', public_last_name_hidden_reason: 'Az 12/26')
    @referee = create(:referee, vorname: 'Max', nachname: 'Schmidt', geburtsdatum: Date.new(1990, 3, 4),
                                email: 'max@gmx.de', strasse: 'Echtweg', hausnummer: '5a', plz: '10115', ort: 'Berlin',
                                telefonnummer: '0151 1234567')
    @game = create(:game,
                   players: { 'home' => [{ 'player_id' => @player.id, 'player_firstname' => 'Anna',
                                           'player_name' => 'Müller', 'trikot_number' => 7 }],
                              'guest' => [] },
                   home_team_coaches: { 'coach1_string' => 'Weber, Tom', 'coach1_first_name' => 'Tom',
                                        'coach1_last_name' => 'Weber' },
                   referee1_string: '123 Schmidt, Max',
                   time_keeper_string: 'Weber, Tom',
                   referee_notes: 'Max Schmidt war krank')
    PaperTrail::Version.create!(item_type: 'Player', item_id: @player.id, event: 'update',
                                object: { last_name: 'Müller' }.to_yaml)
  end

  def run_pseudonymization
    Staging::Pseudonymization.new(pseudonymizer: @p, log: ->(_msg) {}).run!
  end

  test 'Zustimmung zum Zweitlizenz-Antrag: Namen der Sorgeberechtigten und Grund ersetzt (#1087)' do
    request = GfLicenseRequest.create!(kind: 'second_license', player: @player, season_id: 18,
                                       requested_role: 'zweitlizenz')
    consent = request.consents.create!(party: 'person', signer_name: 'Kim Weber', second_signer_name: 'Alex Schmidt',
                                       document_reject_reason: 'Name Weber falsch')
    run_pseudonymization
    consent.reload

    assert_no_match(/Weber/, consent.signer_name)
    assert_no_match(/Schmidt/, consent.second_signer_name)
    assert_equal Staging::Pseudonymization::PLACEHOLDER, consent.document_reject_reason
  end

  test 'Spieler: Nachname, Geburtstag und Mail ersetzt, Vorname und Jahr bleiben' do
    run_pseudonymization
    @player.reload

    assert_equal 'Anna', @player.first_name
    assert_equal @p.last_name('Müller'), @player.last_name
    assert_equal 2010, @player.birthdate.year
    assert_equal @p.birthdate('2010-05-17', 'Anna', 'Müller'), @player.birthdate
    assert @player.email.end_with?('@staging.saisonmanager.de')
    assert_equal Staging::Pseudonymization::PLACEHOLDER, @player.public_last_name_hidden_reason
  end

  test 'Schiri: Adresse und Telefon ersetzt, PLZ und Ort bleiben' do
    run_pseudonymization
    @referee.reload

    assert_equal @p.last_name('Schmidt'), @referee.nachname
    assert_equal 1990, @referee.geburtsdatum.year
    assert_equal 'Musterstraße', @referee.strasse
    # '5a', weil die Ersatznummer aus der ID kommt und zufällig '5' sein kann.
    assert_match(/\A\d+\z/, @referee.hausnummer)
    assert_equal %w[10115 Berlin], [@referee.plz, @referee.ort]
    assert_not_includes @referee.telefonnummer, '1234567'
  end

  test 'Spielbericht: Schnappschuss, Trainer und Namensfelder passen zum Profil' do
    run_pseudonymization
    @game.reload
    schmidt = @p.last_name('Schmidt')
    weber = @p.last_name('Weber')

    assert_equal Player.find(@player.id).last_name, @game.players['home'][0]['player_name']
    assert_equal 'Anna', @game.players['home'][0]['player_firstname']
    assert_equal "123 #{schmidt}, Max", @game.referee1_string
    assert_equal "#{weber}, Tom", @game.time_keeper_string
    assert_equal weber, @game.home_team_coaches['coach1_last_name']
    assert_equal "#{weber}, Tom", @game.home_team_coaches['coach1_string']
    assert_equal Staging::Pseudonymization::PLACEHOLDER, @game.referee_notes
  end

  test 'Versionen, Mailprotokoll und YouTube-Zugang sind danach leer' do
    EmailLog.create!(recipient: 'anna@web.de', subject: 'x', sent_at: Time.current)
    ActiveRecord::Base.connection.execute(
      "INSERT INTO stream_credentials (refresh_token_ciphertext, singleton, created_at, updated_at) " \
      "VALUES ('geheim', 0, now(), now())"
    )

    run_pseudonymization

    assert_equal 0, PaperTrail::Version.count
    assert_equal 0, EmailLog.count
    assert_equal 0, ActiveRecord::Base.connection.select_value('SELECT COUNT(*) FROM stream_credentials').to_i
  end

  test 'Korrekturantraege: neuer Nachname und neues Geburtsdatum ersetzt' do
    club = create(:club)
    user = create(:user)
    name_req = PlayerChangeRequest.create!(player: @player, club_id: club.id, requested_by_user_id: user.id,
                                           correction_type: 'last_name', new_value: 'Neumann')
    date_req = PlayerChangeRequest.create!(player: @player, club_id: club.id, requested_by_user_id: user.id,
                                           correction_type: 'birthdate', new_value: '2010-08-09')

    run_pseudonymization

    assert_equal @p.last_name('Neumann'), name_req.reload.new_value
    assert_match(/\A2010-\d\d-\d\d\z/, date_req.reload.new_value)
    assert_not_equal '2010-08-09', date_req.new_value
  end

  test 'Lizenzhistorie und Deaktivierung: Freitext weg, feste Gruende bleiben' do
    history = [{ 'license_status_id' => 4, 'reason' => 'Vereinsaustritt' },
               { 'license_status_id' => 3, 'reason' => 'Attest von Dr. Weber fehlt' },
               { 'license_status_id' => 4, 'reason' => 'Sonstiges: zieht zu Oma Müller' }]
    @player.update_columns(licenses: [{ 'id' => 'l1', 'history' => history }],
                           deactivation_reason: 'Sonstiges: zieht zu Oma Müller')

    run_pseudonymization
    reasons = @player.reload.licenses.first['history'].pluck('reason')

    assert_equal ['Vereinsaustritt', Staging::Pseudonymization::PLACEHOLDER, 'Sonstiges: [entfernt]'], reasons
    assert_equal 'Sonstiges: [entfernt]', @player.deactivation_reason
  end

  test 'Zweitlizenz-Antrag und Lizenz: Adressen, Links und Begründungen ersetzt (#1063)' do
    @player.update_columns(licenses: [{ 'id' => 'l1', 'guardian_email' => 'mama@web.de',
                                        'gf_exception' => { 'reason' => 'Absprache mit Frau Weber' },
                                        'gf_role_history' => [{ 'reason' => 'Fehler von Herrn Weber' },
                                                              { 'reason' => 'season_end' }],
                                        'history' => [] }])
    request = GfLicenseRequest.create!(kind: 'second_license', player_id: @player.id, season_id: 18,
                                       requested_role: 'zweitlizenz', decision_reason: 'Keine Zustimmung: Weber',
                                       data: { 'override_reason' => 'Telefonat mit Herrn Weber' })
    consent = request.consents.create!(party: 'person', email: 'mama@web.de', last_sent_to: 'mama@web.de',
                                       token_digest: 'abc', reason: 'Oma Müller sagt nein')

    run_pseudonymization
    consent.reload
    request.reload
    license = @player.reload.licenses.first

    assert consent.email.end_with?('@staging.saisonmanager.de')
    assert consent.last_sent_to.end_with?('@staging.saisonmanager.de')
    assert_nil consent.token_digest
    assert_equal Staging::Pseudonymization::PLACEHOLDER, consent.reason
    assert_equal Staging::Pseudonymization::PLACEHOLDER, request.decision_reason
    assert_equal Staging::Pseudonymization::PLACEHOLDER, request.data['override_reason']
    assert license['guardian_email'].end_with?('@staging.saisonmanager.de')
    assert_equal Staging::Pseudonymization::PLACEHOLDER, license['gf_exception']['reason']
    assert_equal [Staging::Pseudonymization::PLACEHOLDER, 'season_end'], license['gf_role_history'].pluck('reason')
  end

  test 'Ereignisse der Erst-/Zweitlizenz: Freitext ersetzt, feste Gründe bleiben (#1061)' do
    pair = GfLicensePair.create!(player_id: @player.id, season_id: 18, erst_license_id: 'a', zweit_license_id: 'b')
    free = pair.events.create!(kind: 'correction', entry_id: 'e1', reason: 'Fehler von Herrn Weber',
                               reclassified_reason: 'laut Frau Weber')
    fixed = pair.events.create!(kind: 'dissolve', entry_id: 'e2', reason: 'season_end')
    word = pair.events.create!(kind: 'correction', entry_id: 'e3', reason: 'weber')

    run_pseudonymization

    assert_equal Staging::Pseudonymization::PLACEHOLDER, free.reload.reason
    assert_equal Staging::Pseudonymization::PLACEHOLDER, free.reclassified_reason
    assert_equal 'season_end', fixed.reload.reason
    assert_equal Staging::Pseudonymization::PLACEHOLDER, word.reload.reason, 'ein Wort ist Freitext'
  end

  test 'Kursanmeldung: Trefferhinweise und Freitextantworten' do
    lv = create(:state_association)
    course = RefereeCourse.create!(title: 'F-Kurs', course_type: 'f', state_association: lv,
                                   fee_member_cents: 0, fee_non_member_cents: 0,
                                   sessions: [{ 'starts_at' => '2026-11-21T09:00:00+01:00' }])
    size = course.fields.create!(label: 'T-Shirt', field_type: 'select', options: %w[S M L])
    note = course.fields.create!(label: 'Anmerkung', field_type: 'textarea')
    hint = { 'id' => @referee.id, 'vorname' => 'Max', 'nachname' => 'Schmidt', 'geburtsdatum' => '1990-03-04' }
    reg = course.registrations.create!(vorname: 'Lea', nachname: 'Koch', geburtsdatum: Date.new(2008, 2, 3),
                                       email: 'lea@web.de', match_candidates: [hint],
                                       custom_answers: { size.id.to_s => 'M', note.id.to_s => 'Allergie: Nüsse' })

    run_pseudonymization
    reg.reload
    @referee.reload

    assert_equal @referee.nachname, reg.match_candidates.first['nachname']
    assert_equal @referee.geburtsdatum.iso8601, reg.match_candidates.first['geburtsdatum']
    assert_equal 'M', reg.custom_answers[size.id.to_s]
    assert_equal Staging::Pseudonymization::PLACEHOLDER, reg.custom_answers[note.id.to_s]
    assert_equal @p.last_name('Koch'), reg.nachname
  end

  test 'die Selbstpruefung schlaegt an, wenn ein Wert nicht wie erwartet ersetzt ist' do
    run = Staging::Pseudonymization.new(pseudonymizer: @p, log: ->(_msg) {})
    # Ein Schritt, der den Wert hinterher wieder verfälscht, wie ein
    # vergessener oder doppelt laufender Schreibweg.
    def run.people
      super
      conn.execute("UPDATE players SET last_name = 'Müller'")
    end

    error = assert_raises(RuntimeError) { run.run! }
    assert_match(/players: \d+ Werte nicht wie erwartet/, error.message)
  end

  test 'die Selbstpruefung schlaegt an, wenn Namen unveraendert bleiben' do
    identity = Class.new(Staging::Pseudonymizer) do
      def last_name(real) = real
    end.new(salt: 'x')

    error = assert_raises(RuntimeError) do
      Staging::Pseudonymization.new(pseudonymizer: identity, log: ->(_msg) {}).run!
    end
    assert_match(/unvollständig/, error.message)
  end

  test 'der Rake-Task bricht gegen eine Nicht-Staging-DB ab' do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    task = Rake::Task['staging:pseudonymize']
    task.reenable

    assert_raises(SystemExit) { capture_io { task.invoke } }
    assert_equal 'Müller', @player.reload.last_name
  end
end
