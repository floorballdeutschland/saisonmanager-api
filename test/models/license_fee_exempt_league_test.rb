require 'test_helper'

# Lizenzen kostenfreier Ligen (#1005), etwa einer Auswahl-Trophy, fallen aus
# der Gebuehrenrechnung und stehen stattdessen in einer eigenen Liste.
#
# Bis hierher stand eine Trophy ohne Ligaklasse in der Rangfolge zwar ganz
# hinten, wurde aber Hauptlizenz, wenn der Spieler keine andere Lizenz hatte
# oder seine Vereinslizenz in einer Liga ohne Klasse spaeter erteilt wurde.
class LicenseFeeExemptLeagueTest < ActiveSupport::TestCase
  setup do
    create(:setting, current_season_id: '18')
    @user = create(:user)
    @trophy = create(:league, :current_season, league_class_id: nil, name: 'U17 Trophy', license_fee_exempt: true)
    @kleinfeld = create(:league, :current_season, league_class_id: nil)
    @rl = create(:league, :current_season, league_class_id: 'rl')
    @team_trophy = create(:team, league: @trophy)
    @team_kleinfeld = create(:team, league: @kleinfeld)
    @team_rl = create(:team, league: @rl)
  end

  def lizenz(id, team, erteilt_vor_tagen)
    { 'id' => id, 'team_id' => team.id, 'season_id' => '18',
      'league_class_id' => team.league.league_class_id,
      'history' => [
        { 'license_status_id' => License::REQUESTED, 'created_at' => (erteilt_vor_tagen + 1).days.ago.iso8601 },
        { 'license_status_id' => License::APPROVED, 'created_at' => erteilt_vor_tagen.days.ago.iso8601 }
      ] }
  end

  def rechnung
    LicenseFeeCalculation.start_calculation(@user.id, '18')
  end

  def lizenzen(calc, player)
    main = calc.interal_hash.compact.select { |r| r[:id] == player.id && r[:license_id].present? }
    other = calc.other_hash.select { |r| r[:id] == player.id }
    exempt = calc.exempt_hash.select { |r| r[:id] == player.id }
    [main, other, exempt].map { |rows| rows.map { |r| r[:license_id] } }
  end

  test 'nur eine Trophy-Lizenz: keine Hauptlizenz, die Lizenz steht unter kostenfrei' do
    spieler = create(:player, licenses: [lizenz('t', @team_trophy, 5)])

    calc = rechnung

    assert_equal [[], [], ['t']], lizenzen(calc, spieler)
    row = calc.exempt_hash.find { |r| r[:id] == spieler.id }
    assert_equal 'Liga kostenfrei: U17 Trophy', row[:fee_exempt_reason]
  end

  # Vorher gewann bei gleicher (fehlender) Klasse die frueher erteilte Lizenz,
  # also die der Trophy.
  test 'Trophy frueher erteilt als die Vereinslizenz ohne Klasse: die Vereinslizenz ist Hauptlizenz' do
    spieler = create(:player, licenses: [lizenz('t', @team_trophy, 30), lizenz('k', @team_kleinfeld, 2)])

    assert_equal [['k'], [], ['t']], lizenzen(rechnung, spieler)
  end

  test 'Vereinslizenz mit Klasse bleibt Hauptlizenz, die Trophy wird keine Zusatzlizenz' do
    spieler = create(:player, licenses: [lizenz('r', @team_rl, 10), lizenz('t', @team_trophy, 3)])

    assert_equal [['r'], [], ['t']], lizenzen(rechnung, spieler)
  end

  test 'ohne kostenfreie Liga bleibt alles beim Alten' do
    @trophy.update!(license_fee_exempt: false)
    spieler = create(:player, licenses: [lizenz('t', @team_trophy, 30), lizenz('k', @team_kleinfeld, 2)])

    assert_equal [['t'], ['k'], []], lizenzen(rechnung, spieler)
  end

  test 'eine kostenfreie Liga einer anderen Saison zaehlt nicht' do
    @trophy.update!(season_id: '17')
    assert_empty League.license_fee_exempt_team_leagues('18')
    assert_equal({ @team_trophy.id => 'U17 Trophy' }, League.license_fee_exempt_team_leagues('17'))
  end

  test 'die JSON-Ausgabe der Liga verschweigt das Feld' do
    assert_not @trophy.as_json.key?('license_fee_exempt')
    assert_not JSON.parse(@trophy.to_json).key?('license_fee_exempt')
    assert_not @trophy.full_hash.key?(:license_fee_exempt)
  end
end
