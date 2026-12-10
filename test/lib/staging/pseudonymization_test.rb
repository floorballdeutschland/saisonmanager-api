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
                                email: 'max@gmx.de', strasse: 'Echtweg 5', plz: '10115', ort: 'Berlin',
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
    assert_match(/\AMusterstraße \d+\z/, @referee.strasse)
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
