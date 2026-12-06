require 'test_helper'

class TransferRequestTest < ActiveSupport::TestCase
  def setup
    @state_association = create(:state_association)
    @requesting_club   = Club.create!(name: 'Neuer Verein', short_name: 'NV',
                                      state_association_id: @state_association.id)
    @former_club       = Club.create!(name: 'Alter Verein', short_name: 'AV',
                                      state_association_id: @state_association.id)
    @user              = create(:user, :admin)
    create(:setting, current_season_id: '18')

    @player = create(:player, clubs: [
      { 'club_id' => @former_club.id, 'home_club' => true, 'valid_until' => nil }
    ])
  end

  def build_transfer_request(attrs = {})
    TransferRequest.new({
      player:          @player,
      requesting_club: @requesting_club,
      former_club:     @former_club,
      created_by:      @user.id,
      season_id:       18,
      request_type:    'transfer'
    }.merge(attrs))
  end

  # ---------------------------------------------------------------------------
  # 1. Default status
  # ---------------------------------------------------------------------------

  test 'frischer TransferRequest hat Status pending_club' do
    tr = build_transfer_request
    tr.save!
    assert_equal 'pending_club', tr.status
  end

  # ---------------------------------------------------------------------------
  # 2. player_confirmation_token wird vor dem Speichern erzeugt
  # ---------------------------------------------------------------------------

  test 'player_confirmation_token ist nach create nicht nil und hat eine Länge' do
    tr = build_transfer_request
    assert_nil tr.player_confirmation_token, 'Vor dem Speichern darf kein Token gesetzt sein'
    tr.save!
    assert_not_nil tr.player_confirmation_token
    assert_not tr.player_confirmation_token.empty?
  end

  test 'in der Datenbank steht nur der Digest des Bestaetigungslinks' do
    tr = build_transfer_request
    tr.save!
    token = tr.player_confirmation_token

    assert_equal Digest::SHA256.hexdigest(token), tr.reload.player_confirmation_token_digest
    assert_not_includes TransferRequest.column_names, 'player_confirmation_token'
    row = TransferRequest.connection.select_one("SELECT * FROM transfer_requests WHERE id = #{tr.id}")
    assert_not_includes row.values.map(&:to_s), token, 'Klartext darf in keiner Spalte stehen'
    assert_equal tr, TransferRequest.find_by_player_confirmation_token(token)
  end

  # Ein beendeter Antrag hat keinen Digest mehr. Die Suche nach einem leeren
  # oder fehlenden Token darf ihn trotzdem nie finden.
  test 'leeres, fehlendes oder fremdes Token findet keinen Antrag' do
    tr = build_transfer_request
    tr.save!
    tr.update_columns(player_confirmation_token_digest: nil)

    assert_nil TransferRequest.find_by_player_confirmation_token(nil)
    assert_nil TransferRequest.find_by_player_confirmation_token('')
    assert_nil TransferRequest.find_by_player_confirmation_token(['x'])
    assert_nil TransferRequest.find_by_player_confirmation_token('falsch')
  end

  test 'ein neuer Link entwertet den vorherigen' do
    tr = build_transfer_request
    tr.save!
    alt = tr.player_confirmation_token
    neu = tr.issue_player_confirmation_token!

    assert_not_equal alt, neu
    assert_nil TransferRequest.find_by_player_confirmation_token(alt)
    assert_equal tr, TransferRequest.find_by_player_confirmation_token(neu)
  end

  # ---------------------------------------------------------------------------
  # 3. execute_transfer! überträgt den Spieler zum neuen Verein
  # ---------------------------------------------------------------------------

  test 'nach execute_transfer! hat der Spieler genau einen aktiven home_club == requesting_club' do
    tr = build_transfer_request
    tr.status = 'pending_lv'
    tr.save!

    # deliver_later nicht ausführen
    TransferRequestMailer.stub(:transfer_completed, OpenStruct.new(deliver_later: nil)) do
      tr.execute_transfer!(@user.id)
    end

    @player.reload
    active_home_clubs = @player.clubs.select { |c| c['home_club'] == true && c['valid_until'].nil? }
    assert_equal 1, active_home_clubs.size, 'Genau ein aktiver Home-Club erwartet'
    assert_equal @requesting_club.id, active_home_clubs.first['club_id'],
                 'Aktiver Home-Club muss der requesting_club sein'
  end

  test 'nach execute_transfer! hat der alte Home-Club-Eintrag ein valid_until gesetzt' do
    tr = build_transfer_request
    tr.status = 'pending_lv'
    tr.save!

    TransferRequestMailer.stub(:transfer_completed, OpenStruct.new(deliver_later: nil)) do
      tr.execute_transfer!(@user.id)
    end

    @player.reload
    old_home_entries = @player.clubs.select do |c|
      c['club_id'] == @former_club.id && c['home_club'] == true
    end
    assert old_home_entries.all? { |c| c['valid_until'].present? },
           'Alle früheren Home-Club-Einträge müssen valid_until gesetzt haben'
  end

  test 'nach execute_transfer! hat der TransferRequest den Status approved' do
    tr = build_transfer_request
    tr.status = 'pending_lv'
    tr.save!

    TransferRequestMailer.stub(:transfer_completed, OpenStruct.new(deliver_later: nil)) do
      tr.execute_transfer!(@user.id)
    end

    assert_equal 'approved', tr.reload.status
  end

  # ---------------------------------------------------------------------------
  # 4. execute_release! fügt sekundären Verein hinzu, ohne home_club zu ändern
  # ---------------------------------------------------------------------------

  test 'nach execute_release! hat der Spieler zwei Club-Einträge' do
    tr = build_transfer_request(request_type: 'release')
    tr.status = 'pending_lv'
    tr.save!

    TransferRequestMailer.stub(:transfer_completed, OpenStruct.new(deliver_later: nil)) do
      tr.execute_release!(@user.id)
    end

    @player.reload
    assert_equal 2, @player.clubs.size, 'Erwartet: ursprünglicher Home-Club + neuer sekundärer Club'
  end

  test 'nach execute_release! bleibt der Home-Club unverändert' do
    tr = build_transfer_request(request_type: 'release')
    tr.status = 'pending_lv'
    tr.save!

    TransferRequestMailer.stub(:transfer_completed, OpenStruct.new(deliver_later: nil)) do
      tr.execute_release!(@user.id)
    end

    @player.reload
    active_home_clubs = @player.clubs.select { |c| c['home_club'] == true && c['valid_until'].nil? }
    assert_equal 1, active_home_clubs.size
    assert_equal @former_club.id, active_home_clubs.first['club_id'],
                 'Home-Club darf sich durch execute_release! nicht ändern'
  end

  test 'nach execute_release! ist requesting_club als sekundärer Club eingetragen' do
    tr = build_transfer_request(request_type: 'release')
    tr.status = 'pending_lv'
    tr.save!

    TransferRequestMailer.stub(:transfer_completed, OpenStruct.new(deliver_later: nil)) do
      tr.execute_release!(@user.id)
    end

    @player.reload
    secondary = @player.clubs.find { |c| c['club_id'] == @requesting_club.id }
    assert_not_nil secondary, 'requesting_club muss als sekundärer Club eingetragen sein'
    assert_equal false, secondary['home_club']
  end

  # ---------------------------------------------------------------------------
  # Kuerzel des Landesverbands in der Ausfuhr (#439)
  # ---------------------------------------------------------------------------

  test 'as_json fuehrt zu beiden Vereinen das Kuerzel des Landesverbands' do
    tr = build_transfer_request
    tr.save!

    json = tr.as_json
    assert_equal @state_association.short_name, json[:requesting_club][:state_association_short_name]
    assert_equal @state_association.short_name, json[:former_club][:state_association_short_name]
  end

  # Der eingetragene Verband, nicht der Spielverbund: Genehmigt wird von der
  # Wurzel des Verbandsbaums, abgerechnet aber beim Kind-LV -- und die Ausfuhr
  # ist die Abrechnungsdatei.
  test 'as_json nennt den eingetragenen Landesverband, nicht dessen Elternverband' do
    verbund = create(:state_association, short_name: 'VERB')
    kind    = create(:state_association, short_name: 'KIND', parent: verbund)
    @requesting_club.update!(state_association_id: kind.id)

    tr = build_transfer_request
    tr.save!

    assert_equal 'KIND', tr.as_json[:requesting_club][:state_association_short_name]
  end

  # Kein Rueckfall auf den Verbandsnamen: eine Spalte, die mal ein Kuerzel und
  # mal einen ausgeschriebenen Namen traegt, ist nicht auswertbar.
  test 'as_json laesst das Kuerzel leer, wenn der Verband keines traegt' do
    ohne_kuerzel = create(:state_association, name: 'Verband ohne Kuerzel', short_name: nil)
    @requesting_club.update!(state_association_id: ohne_kuerzel.id)

    tr = build_transfer_request
    tr.save!

    assert_nil tr.as_json[:requesting_club][:state_association_short_name]
  end

  test 'as_json laesst das Kuerzel leer, wenn der Verein keinen Landesverband hat' do
    @former_club.update!(state_association_id: nil)

    tr = build_transfer_request
    tr.save!

    assert_nil tr.as_json[:former_club][:state_association_short_name]
  end

  # ---------------------------------------------------------------------------
  # NULL in players.clubs / players.licenses (Sentry SAISONMANAGER-56)
  #
  # Nicht jedes Profil ohne Lizenz traegt NULL -- ueber die Oberflaeche angelegte
  # Spieler bekommen den Spalten-Default []. NULL steht in einem Teil des
  # Altbestands (auf Prod 234 von 31.600 Profilen, alle in `licenses`).
  # Zurueckgesetzt wird per update_columns, weil setup und Factory beide Spalten
  # bereits mit [] fuellen.
  # ---------------------------------------------------------------------------

  test 'execute_transfer! vollzieht den Wechsel auch ohne Lizenz-Sammlung' do
    @player.update_columns(licenses: nil)

    tr = build_transfer_request
    tr.status = 'pending_lv'
    tr.save!

    TransferRequestMailer.stub(:transfer_completed, OpenStruct.new(deliver_later: nil)) do
      tr.execute_transfer!(@user.id)
    end

    assert_equal 'approved', tr.reload.status

    @player.reload
    active_home_clubs = @player.clubs.select { |c| c['home_club'] == true && c['valid_until'].nil? }
    club_ids = active_home_clubs.map { |c| c['club_id'] }
    assert_equal [@requesting_club.id], club_ids
  end

  test 'execute_transfer! vollzieht den Wechsel auch ohne Vereins-Sammlung' do
    @player.update_columns(clubs: nil)

    tr = build_transfer_request
    tr.status = 'pending_lv'
    tr.save!

    TransferRequestMailer.stub(:transfer_completed, OpenStruct.new(deliver_later: nil)) do
      tr.execute_transfer!(@user.id)
    end

    assert_equal 'approved', tr.reload.status

    @player.reload
    active_home_clubs = @player.clubs.select { |c| c['home_club'] == true && c['valid_until'].nil? }
    club_ids = active_home_clubs.map { |c| c['club_id'] }
    assert_equal [@requesting_club.id], club_ids
  end

  # Der Widerruf ist der Weg, auf dem NULL auch nach diesem Fix noch ankommt:
  # Er trifft immer eine Freigabe, die frueher erteilt wurde, deren Spieler also
  # nie durch die Normalisierung gelaufen ist. Deshalb wird hier erst NACH dem
  # Vollzug genullt. Ueber `invalidate_release_licenses!` lief dabei derselbe
  # `player.licenses.each`, der SAISONMANAGER-56 ausgeloest hat -- die Freigabe
  # liess sich schlicht nicht widerrufen.
  test 'revoke_release! widerruft die Freigabe auch ohne Lizenz-Sammlung' do
    tr = build_transfer_request(request_type: 'release')
    tr.status = 'pending_lv'
    tr.save!

    TransferRequestMailer.stub(:transfer_completed, OpenStruct.new(deliver_later: nil)) do
      tr.execute_release!(@user.id)
    end

    @player.update_columns(licenses: nil)

    TransferRequestMailer.stub(:release_revoked, OpenStruct.new(deliver_later: nil)) do
      tr.revoke_release!(@user.id, 'Testwiderruf')
    end

    assert_equal 'revoked', tr.reload.status

    @player.reload
    zweitverein = @player.clubs.find { |c| c['club_id'] == @requesting_club.id }
    assert_not_nil zweitverein, 'Die Zweitmitgliedschaft muss weiterhin verzeichnet sein'
    assert zweitverein['valid_until'].present?,
           'Der Widerruf muss die Zweitmitgliedschaft beenden'
  end

  test 'execute_release! traegt den sekundaeren Verein auch ohne Vereins-Sammlung ein' do
    @player.update_columns(clubs: nil)

    tr = build_transfer_request(request_type: 'release')
    tr.status = 'pending_lv'
    tr.save!

    TransferRequestMailer.stub(:transfer_completed, OpenStruct.new(deliver_later: nil)) do
      tr.execute_release!(@user.id)
    end

    @player.reload
    secondary = @player.clubs.find { |c| c['club_id'] == @requesting_club.id }
    assert_not_nil secondary, 'requesting_club muss als sekundaerer Club eingetragen sein'
  end
end
