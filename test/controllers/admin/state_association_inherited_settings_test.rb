require 'test_helper'

# Die Verbandsmaske sperrt den Block „Einstellungen" bei einem untergeordneten
# Landesverband. Ein direkter API-Aufruf umgeht die Maske, deshalb verwirft der
# Controller die Felder – sonst schriebe ein regionaler SBK weiter Werte, die
# niemand mehr liest, und die beim Lösen des Verbunds wieder auftauchten.
module Admin
  class StateAssociationInheritedSettingsTest < ActionDispatch::IntegrationTest
    setup do
      create(:setting)
      @verbund = create(:state_association, scan_required: true)
      @child = create(:state_association, parent: @verbund)
    end

    test 'Admin kann die Einstellungen eines Kind-LV nicht ueberschreiben' do
      login(create(:user, :admin))

      patch "/api/v2/admin/state_associations/#{@child.id}",
            params: { state_association: flipped_settings }

      assert_response :success
      @child.reload
      StateAssociation::INHERITED_SETTINGS.each do |setting|
        assert_equal default_for(setting), @child.public_send(setting),
                     "#{setting} wurde am Kind-LV gespeichert"
      end
    end

    test 'Stammdaten des Kind-LV bleiben trotzdem pflegbar' do
      login(create(:user, :admin))

      patch "/api/v2/admin/state_associations/#{@child.id}",
            params: { state_association: { short_name: 'NEU', scan_required: true } }

      assert_response :success
      assert_equal 'NEU', @child.reload.short_name
      assert_not @child.scan_required
    end

    test 'ohne Verbund bleiben die Einstellungen pflegbar' do
      login(create(:user, :admin))

      patch "/api/v2/admin/state_associations/#{@verbund.id}",
            params: { state_association: { report_form_email_enabled: true } }

      assert_response :success
      assert @verbund.reload.report_form_email_enabled
    end

    # Gegenstueck zum Sperr-Test oben, und zwar strukturell ueber dieselbe
    # Konstante: Eine neue Einstellung, die jemand in INHERITED_SETTINGS
    # eintraegt, aber in der permit-Liste vergisst, wuerde vom negativen Test
    # allein nicht auffallen -- ein Feld, das nie geschrieben wird, besteht ihn.
    # Genau so waere `requested_license_playable` als stiller Schalter in die
    # Maske gekommen.
    #
    # Alle drei Ansetzungs-Optionen zusammen gesetzt, weil sie gestaffelt sind:
    # normalize_referee_assignment_switches! zwingt die unteren auf false,
    # solange der Hauptschalter fehlt.
    test 'ohne Verbund laesst sich jede Einstellung auch wirklich setzen' do
      login(create(:user, :admin))

      patch "/api/v2/admin/state_associations/#{@verbund.id}",
            params: { state_association: flipped_settings }

      assert_response :success
      @verbund.reload
      (StateAssociation::INHERITED_SETTINGS - [:coach_assignment_enabled]).each do |setting|
        assert_equal flipped_value(setting), @verbund.public_send(setting),
                     "#{setting} wurde nicht gespeichert (fehlt es in der permit-Liste?)"
      end
    end

    # Die Coach-Ansetzung gehört zum reduzierten Modus und schließt die
    # Personenebene aus, die der Test oben einschaltet. Deshalb hier für sich,
    # mit derselben Frage: kommt der Wert durch die permit-Liste?
    test 'ohne Verbund laesst sich die Coach-Ansetzung setzen' do
      login(create(:user, :admin))

      patch "/api/v2/admin/state_associations/#{@verbund.id}",
            params: { state_association: { referee_assignment_external_enabled: true,
                                           referee_assignment_enabled: false,
                                           coach_assignment_enabled: true } }

      assert_response :success
      assert @verbund.reload.coach_assignment_enabled
    end

    # parent_id darf nur ein globaler Admin schicken; für alle anderen streicht
    # `permit` den Schlüssel. Die Sperre darf deshalb nicht allein am Parameter
    # hängen, sonst schriebe der SBK des Kind-LV weiter durch.
    test 'SBK des Kind-LV schreibt die Einstellungen nicht durch' do
      go = create(:game_operation, state_association: @child)
      login(create(:user, :sbk_scoped, game_operation_id: go.id))

      patch "/api/v2/admin/state_associations/#{@child.id}",
            params: { state_association: { scan_required: true } }

      assert_response :success
      assert_not @child.reload.scan_required
    end

    # Die Einstellungen der Wurzel gelten seit dieser Umstellung fuer den ganzen
    # Teilbaum. `scoped_state_associations` gibt einem regionalen SBK aber den
    # Teilbaum seiner *Wurzel* frei, also auch die Wurzel selbst und die
    # Geschwister -- fuer Logo und Stammdaten gewollt, fuer die Einstellungen
    # waere es der Umweg um die Sperre am eigenen Datensatz.
    test 'SBK des Kind-LV kommt auch ueber den Verbund nicht an die Einstellungen' do
      sibling = create(:state_association, parent: @verbund)
      go = create(:game_operation, state_association: @child)
      login(create(:user, :sbk_scoped, game_operation_id: go.id))

      patch "/api/v2/admin/state_associations/#{@verbund.id}",
            params: { state_association: { report_form_email_enabled: true } }

      assert_response :success
      assert_not @verbund.reload.report_form_email_enabled
      assert_not @child.reload.effective_report_form_email_enabled
      assert_not sibling.reload.effective_report_form_email_enabled
    end

    # Gegenprobe: der SBK des Verbunds selbst darf sie sehr wohl setzen, und
    # zwar wirksam fuer seine untergeordneten Landesverbaende.
    test 'SBK des Verbunds setzt die Einstellungen fuer den Teilbaum' do
      go = create(:game_operation, state_association: @verbund)
      login(create(:user, :sbk_scoped, game_operation_id: go.id))

      patch "/api/v2/admin/state_associations/#{@verbund.id}",
            params: { state_association: { report_form_email_enabled: true } }

      assert_response :success
      assert @verbund.reload.report_form_email_enabled
      assert @child.reload.effective_report_form_email_enabled
    end

    # Die uebrigen Felder bleiben fuer den SBK des Kind-LV erreichbar: Wer die
    # Vereine eines Verbands betreut, pflegt dessen Stammdaten mit.
    test 'Stammdaten des Verbunds bleiben fuer den SBK des Kind-LV pflegbar' do
      go = create(:game_operation, state_association: @child)
      login(create(:user, :sbk_scoped, game_operation_id: go.id))

      patch "/api/v2/admin/state_associations/#{@verbund.id}",
            params: { state_association: { short_name: 'VBD' } }

      assert_response :success
      assert_equal 'VBD', @verbund.reload.short_name
    end

    test 'Detail-Endpunkt liefert die geerbten Werte' do
      login(create(:user, :admin))

      get "/api/v2/admin/state_associations/#{@child.id}"

      assert_response :success
      body = response.parsed_body
      assert body['effective_scan_required']
      assert_not body['scan_required']
      assert_not body['effective_report_form_email_enabled']
    end

    # Jede Einstellung auf das GEGENTEIL ihres Spaltenstandards. Ein Schalter,
    # der standardmaessig an ist (team_info_editable_during_season), bestuende
    # einen Test, der ueberall `true` schickt und `true` erwartet, auch wenn er
    # in der permit-Liste fehlt oder gar nicht ankommt.
    def flipped_settings
      StateAssociation::INHERITED_SETTINGS.index_with { |setting| flipped_value(setting) }
    end

    # Bis auf die Fristen (Texte, #1062 Teil B) sind alle Einstellungen
    # Schalter.
    STRING_SETTINGS = { license_deadline: '03-31', second_license_deadline: '01-15',
                        second_license_men_max_class: 'U21', license_request_cutoff: '3-23:59',
                        express_request_cutoff: '5-12:00', gf_quota_limit: 5, gf_quota_top_limit: 1,
                        gf_quota_top_classes: %w[1fbl rl] }.freeze

    def flipped_value(setting)
      STRING_SETTINGS.fetch(setting.to_sym) { !default_for(setting) }
    end

    def default_for(setting)
      return StateAssociation.column_defaults[setting.to_s] if STRING_SETTINGS.key?(setting.to_sym)

      ActiveModel::Type::Boolean.new.cast(StateAssociation.column_defaults[setting.to_s])
    end

    def login(user)
      post '/api/v2/login', params: { username: user.user_name, password: 'password123' }
      assert_response :success
    end
  end
end
