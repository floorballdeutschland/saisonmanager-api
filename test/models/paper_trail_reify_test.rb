require 'test_helper'

# #924: PaperTrail speichert `object` als YAML und liest es mit YAML.safe_load. Erlaubt
# sind nur die Klassen aus ActiveRecord.yaml_column_permitted_classes. Ohne Erweiterung
# scheiterte `reify` bei jeder Spielerversion mit Psych::DisallowedClass, aeltere
# Staende liessen sich nur roh ueber YAML.unsafe_load lesen.
class PaperTrailReifyTest < ActiveSupport::TestCase
  setup do
    create(:setting, current_season_id: '18')
  end

  test 'eine aeltere Spielerversion laesst sich wiederherstellen' do
    player = create(:player, first_name: 'Vorher', birthdate: '1995-04-03')
    player.update!(first_name: 'Nachher')

    restored = player.versions.last.reify

    assert_equal 'Vorher', restored.first_name
    assert_equal Date.new(1995, 4, 3), restored.birthdate.to_date
    assert_not_nil restored.created_at
  end

  test 'auch API-Schluessel, Antraege und gesperrte IPs lassen sich wiederherstellen' do
    key = create(:api_key, name: 'Vorher')
    key.update!(name: 'Nachher')
    assert_equal 'Vorher', key.versions.last.reify.name

    application = create(:api_key_application)
    application.touch
    assert_not_nil application.versions.last.reify

    ip = BlockedIp.create!(ip: '192.0.2.1', reason: 'Test')
    ip.update!(reason: 'Neu')
    assert_equal 'Test', ip.versions.last.reify.reason
  end
end
