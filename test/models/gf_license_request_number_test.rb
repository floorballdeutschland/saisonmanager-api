require 'test_helper'

class GfLicenseRequestNumberTest < ActiveSupport::TestCase
  def number(season_name, **)
    Setting.stub(:season_name, season_name) { GfLicenseRequest.new(id: 42, season_id: 18, **).number }
  end

  test 'Saison, Art und laufende Nummer' do
    assert_equal '2026-27-ZWL-0042', number('2026/2027', kind: 'second_license')
    assert_equal '2026-27-TAU-0042', number('2026/27', kind: 'swap')
  end

  test 'ohne lesbaren Saisonnamen steht die Saison-ID' do
    assert_equal 'S18-ZWL-0042', number(nil, kind: 'second_license')
  end
end
