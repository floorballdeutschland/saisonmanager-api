Rails.application.routes.draw do
  # For details on the DSL available within this file, see https://guides.rubyonrails.org/routing.html
  # Keine Ressourcen-Routen auf Wurzelebene mehr (/players, /users, /teams,
  # /arenas, /leagues, /games, /game_day, /game_operations, /license_fees).
  # Sie spiegelten Teile von api/v2 ohne dessen Rollenprüfungen, und manche
  # Actions dahinter lieferten ungefiltert alle Datensätze. Genutzt wird
  # ausschließlich api/v2.

  # Kalender-Abos auf Wurzelebene: in Produktion NICHT erreichbar, weil nginx nur
  # /api und /verband an Rails weiterreicht. Sie bleiben für die lokale
  # Entwicklung (dort läuft Rails ohne nginx davor) und zeigen auf dieselben
  # Actions wie die nutzbaren Adressen unter api/v2/calendar weiter unten.
  get 'calendar/teams/:id', to: 'teams#calendar', constraints: ->(req) { req.format == :ics }
  get 'calendar/leagues/:id', to: 'leagues#calendar', constraints: ->(req) { req.format == :ics }
  get 'calendar/games/:id', to: 'games#calendar', constraints: ->(req) { req.format == :ics }

  get 'api/v1/ticker/:game_operation_id/:season_id/leagues', to: 'api#leagues'
  get 'api/v1/ticker/games/:id', to: 'api#games'
  get 'api/v1/upcoming_games', to: 'games#users_games'

  get 'internal/update_games/update_start_end', to: 'games#update_start_end'

  scope 'api' do
    scope 'v2' do
      # session handling
      post 'login' => 'sessions#login'
      post 'logout' => 'sessions#logout'

      post 'lost_password' => 'sessions#lost_password'
      post 'reset_password' => 'users#reset_password_token'
      # Benutzername vergessen: mailt alle Kontonamen einer Adresse an diese Adresse.
      post 'forgot_username' => 'sessions#forgot_username'

      # Self-Service-Einstellungen des eingeloggten Users (Name, Sprache, Passwort)
      patch 'user/name' => 'user_settings#update_name'
      patch 'user/language' => 'user_settings#update_language'
      patch 'user/mail-preferences' => 'user_settings#update_mail_preferences'
      put 'user/password' => 'user_settings#update_password'
      # E-Mail-Änderung mit Bestätigung: anstoßen (eingeloggt) + bestätigen (Token aus Mail)
      patch 'user/email' => 'user_settings#update_email'
      post 'user/email/confirm' => 'user_settings#confirm_email'

      get 'teams/:id', to: 'teams#show'
      get 'teams/:id/stats', to: 'teams#stats'
      get 'teams/:id/matches', to: 'teams#matches'
      get 'players/:id/stats', to: 'players#stats'
      # Rangliste ueber Ligen und Saisons und Spielersuche (feedback#81). Nur
      # API-Schluessel mit Zusatzpaket detailed_stats, siehe PlayerRankingController.
      get 'players/search', to: 'player_ranking#search'
      get 'scorer_ranking', to: 'player_ranking#ranking'

      # Kalender-Abos (ICS). Sie liegen hier unter api/v2 und nicht auf
      # Wurzelebene wie die Routen weiter oben, weil nginx ausschließlich /api
      # und /verband an Rails weiterreicht. Ein /calendar/... landete deshalb im
      # Frontend-Fallback, wo der Angular-Router NG04002 wirft – die verlinkten
      # Kalender-Adressen waren nie erreichbar (Sentry SAISONMANAGER-2C).
      #
      # `defaults: { format: :ics }`, damit ein Abo auch ohne .ics-Endung einen
      # Kalender bekommt: Manche Kalender-Programme kürzen die Endung weg,
      # andere fragen mit `Accept: */*`, was sonst je nach Reihenfolge der
      # Formate zufällig entscheidet.
      scope 'calendar', defaults: { format: :ics } do
        get 'teams/:id', to: 'teams#calendar', as: :team_calendar
        get 'leagues/:id', to: 'leagues#calendar', as: :league_calendar
        get 'games/:id', to: 'games#calendar', as: :game_calendar
      end

      resources :leagues do
        member do
          get 'game_days/current/schedule', to: 'leagues#current_schedule'
          get 'game_days/:game_day_number/schedule', to: 'leagues#game_day_schedule'
          get :schedule
          get :table
          get :grouped_table
          get :final_standing
          get :scorer
          get :shot_stats
          get :meta
        end
      end

      scope 'admin' do
        resources :game
        resources :game_day
      end

      get 'admin/leagues', to: 'leagues#admin_league_index'

      post 'admin/leagues', to: 'leagues#admin_league_update'

      # Bewusst nicht 'leagues#destroy': das `resources :leagues` weiter oben
      # würde sonst zusätzlich ein DELETE /api/v2/leagues/:id freischalten.
      delete 'admin/leagues/:id', to: 'leagues#admin_league_delete'

      post 'admin/leagues/import_schedule', to: 'leagues#admin_schedule_import_games'

      get 'admin/leagues/:id/teams', to: 'leagues#admin_league_team_index'
      get 'admin/leagues/:id/game_schedule', to: 'leagues#admin_game_schedule'
      get 'admin/leagues/:id/schedule_import_template', to: 'leagues#admin_schedule_import_template'
      # defaults: Ohne Endung liefert der Endpunkt die Tabellenkalkulations-Fassung,
      # wie es die Nachbarroute schedule_import_template seit jeher tut. Ein
      # unbekanntes Format faengt die Action selbst ab (SCHEDULE_EXPORT_FORMATS).
      get 'admin/leagues/:id/schedule_export', to: 'leagues#admin_schedule_export',
                                               defaults: { format: 'xlsx' }
      get 'admin/leagues/:id/additional_references', to: 'leagues#additional_references'
      get 'admin/leagues/:id/licenses', to: 'players#admin_licenses'
      post 'admin/leagues/:id/copy', to: 'leagues#admin_copy'
      post 'admin/leagues/:id/copy_preround_licenses', to: 'leagues#copy_preround_licenses'
      get 'admin/leagues/:id/continuation_teams', to: 'leagues#continuation_teams'
      put 'admin/leagues/:id/continuation_teams', to: 'leagues#update_continuation_teams'
      post 'admin/leagues/:id/import_teams', to: 'leagues#admin_import_teams'
      post 'admin/leagues/:id/add_existing_teams', to: 'leagues#admin_add_existing_teams'
      delete 'admin/leagues/:id/existing_teams/:team_id', to: 'leagues#admin_remove_existing_team'
      post 'admin/leagues/:id/upload_banner', to: 'leagues#admin_upload_banner'
      delete 'admin/leagues/:id/banner', to: 'leagues#admin_delete_banner'
      post 'admin/leagues/:id/upload_logo', to: 'leagues#admin_upload_logo'
      delete 'admin/leagues/:id/logo', to: 'leagues#admin_delete_logo'

      post 'admin/game_operations/:id/upload_banner', to: 'game_operations#admin_upload_banner'
      delete 'admin/game_operations/:id/banner', to: 'game_operations#admin_delete_banner'
      patch 'admin/game_operations/:id/banner_link', to: 'game_operations#admin_update_banner_link'

      get 'admin/teams/:id', to: 'teams#admin_get_team'
      get 'admin/league/clubs/:callType/:id', to: 'clubs#admin_get_go_clubs'
      get 'admin/game_operations', to: 'game_operations#admin_game_operations'

      post 'admin/teams', to: 'teams#admin_team_update'
      delete 'admin/teams/:id', to: 'teams#destroy'

      get 'admin/clubs/all', to: 'clubs#admin_club_all'
      # Muss vor 'admin/clubs/:id' stehen, sonst greift die :id-Route.
      get 'admin/clubs/role_assignable', to: 'clubs#admin_club_role_assignable'
      get 'admin/clubs', to: 'clubs#admin_club_index'
      get 'admin/clubs/:id/managers', to: 'clubs#admin_club_managers'
      get 'admin/clubs/:id/teams', to: 'clubs#admin_club_teams'
      get 'admin/clubs/:id', to: 'clubs#admin_club'
      post 'admin/clubs', to: 'clubs#admin_club_update'
      post 'admin/clubs/:id/upload_logo', to: 'clubs#admin_upload_logo'
      post 'admin/clubs/:id/deactivate', to: 'clubs#admin_club_deactivate'
      post 'admin/clubs/:id/reactivate', to: 'clubs#admin_club_reactivate'

      patch 'admin/teams/:id/info', to: 'teams#admin_update_info'
      post 'admin/teams/:id/upload_logo', to: 'teams#admin_upload_logo'
      delete 'admin/teams/:id/logo', to: 'teams#admin_delete_logo'

      post 'admin/players/:id/transfer', to: 'players#transfer'
      post 'admin/players/:id/add_additional_club', to: 'players#add_additional_club'
      post 'admin/players/:id/remove_additional_club', to: 'players#remove_additional_club'
      post 'admin/players/:id/deactivate', to: 'players#deactivate'
      post 'admin/players/:id/reactivate', to: 'players#reactivate'
      post 'admin/players/:id/hide_public_last_name', to: 'players#hide_public_last_name'
      post 'admin/players/:id/show_public_last_name', to: 'players#show_public_last_name'
      post 'admin/players/:id/merge', to: 'players#merge'
      get   'admin/vm/players', to: 'players#vm_players_index'
      patch 'admin/vm/players/:id/email', to: 'players#update_email'
      post  'admin/vm/players/import', to: 'players#vm_import'

      post 'admin/players/:id/handle_license_request', to: 'players#handle_license_request'
      post 'admin/players/:id/set_gf_license_role', to: 'players#set_gf_license_role'
      patch 'admin/players/:id/gf_events/:entry_id/reclassify', to: 'players#reclassify_gf_event'

      # Auswahlliste für den Upload am Spielerprofil (Admin::DocumentTypesController
      # ist der Katalog fuer Admin/SBK und kennt den Spieler nicht).
      get    'admin/players/:player_id/document_types',        to: 'admin/license_documents#available_types'
      get    'admin/players/:player_id/license_documents',     to: 'admin/license_documents#index'
      post   'admin/players/:player_id/license_documents',     to: 'admin/license_documents#create'
      get    'admin/players/:player_id/license_documents/:id', to: 'admin/license_documents#show'
      delete 'admin/players/:player_id/license_documents/:id', to: 'admin/license_documents#destroy'

      get    'admin/players/:player_id/suspensions',     to: 'admin/player_suspensions#index'
      post   'admin/players/:player_id/suspensions',     to: 'admin/player_suspensions#create'
      delete 'admin/players/:player_id/suspensions/:id', to: 'admin/player_suspensions#destroy'

      get 'admin/clubs/:club_id/players', to: 'players#admin_players_index'
      get 'admin/players/search', to: 'players#global_search'
      get 'admin/players/:id', to: 'players#admin_player'
      post 'admin/players', to: 'players#admin_player_update'

      # Liste und Kurzname auch unter api/v2: Nur dieser Praefix ist von aussen
      # erreichbar, die gleichnamigen Routen oben sind es (bis auf nginx-Umwege)
      # nicht. Die API-Doku nennt seit jeher diese Pfade.
      get 'game_operations', to: 'game_operations#index'
      get 'game_operations/by_shortname/:name', to: 'game_operations#by_shortname'
      get 'game_operations/:id/leagues/:season_id', to: 'game_operations#index_leagues'
      get 'game_operations/:id/leagues', to: 'game_operations#index_leagues'

      get 'game_operations/:id/clubs/:season_id', to: 'game_operations#index_clubs'
      get 'game_operations/:id/clubs', to: 'game_operations#index_clubs'

      get 'user/clubs_and_teams', to: 'clubs#user_clubs_and_teams'
      get 'vm/clubs_and_teams', to: 'clubs#vm_clubs_and_teams'
      get 'vm/clubs/:id/license_summary', to: 'clubs#vm_license_summary'
      get 'user/team/:id/licenses', to: 'clubs#user_team_licenses'

      post 'user/games/:id/starting/:side/:position/set_player', to: 'games#set_starting_player'
      post 'user/games/:id/award/:side/:award/set_player', to: 'games#set_player_award'

      post 'user/games/:id/lineup/:side/add_player', to: 'games#add_player_to_lineup'
      post 'user/games/:id/lineup/:side/copy_from_last_game', to: 'games#copy_lineup_from_last_game'
      post 'user/games/:id/lineup/:side/remove_player', to: 'games#remove_player'
      post 'user/games/:id/lineup/:side/add_coach/:number', to: 'games#add_coach'
      post 'user/games/:id/lineup/:side/remove_coach/:number', to: 'games#remove_coach'
      post 'user/games/:id/lineup/:side/set_captain', to: 'games#set_captain'
      post 'user/games/:id/events/add', to: 'games#add_event'
      post 'user/games/:id/events/remove', to: 'games#remove_event'
      post 'user/games/:id/events/update', to: 'games#update_event'
      post 'user/games/:id/referees/:referee_number', to: 'games#set_referee'
      post 'user/games/:id/game_status', to: 'games#set_game_status'
      post 'user/games/:id/reopen', to: 'games#reopen_game'

      get 'user/games/:id/editable', to: 'games#editable'

      post 'user/games/:id/set_flag', to: 'games#set_flag'
      post 'user/games/:id/set_field', to: 'games#set_string'

      post 'user/games/:id/checklist_answers', to: 'games#set_checklist_answers'

      get  'games/:id/checklist_veto', to: 'games#show_checklist_veto'
      post 'games/:id/checklist_veto', to: 'games#submit_checklist_veto'

      get  'games/:game_id/referee_report', to: 'game_referee_reports#show'
      post 'games/:game_id/referee_report', to: 'game_referee_reports#create'

      get  'user/games/:game_id/scan', to: 'game_scans#show'
      post 'user/games/:game_id/scan', to: 'game_scans#create'
      delete 'user/games/:game_id/scan', to: 'game_scans#destroy'

      get 'user/games/:id/additional_fields', to: 'games#show_hidden'

      get 'user/leagues/penalties', to: 'leagues#penalties'
      get 'user/leagues/penalty_codes', to: 'leagues#penalty_codes'

      get 'user/leagues/licenses/index', to: 'leagues#user_leagues_license_list_index'
      get 'user/leagues/:id/licenses', to: 'players#user_licenses_temp'

      post 'user/players/:id/request_license', to: 'players#request_license'
      # Zweitlizenz- und Tauschantrag im SM, Kontingent (#1063)
      get 'user/players/:id/gf_second_license_check', to: 'gf_license_requests#second_license_check'
      get 'user/players/:id/gf_swap_check', to: 'gf_license_requests#swap_check'
      get 'user/gf_license_requests', to: 'gf_license_requests#index'
      post 'user/gf_license_requests/swap', to: 'gf_license_requests#create_swap'
      post 'user/gf_license_requests/:id/withdraw', to: 'gf_license_requests#withdraw'
      post 'user/gf_license_consents/:id/decide', to: 'gf_license_requests#decide_club_consent'
      post 'user/gf_license_consents/:id/upload', to: 'gf_license_requests#upload_person_consent'
      post 'user/gf_license_consents/:id/use_form', to: 'gf_license_requests#use_consent_form'
      post 'user/gf_license_consents/:id/resend', to: 'gf_license_requests#resend_person_consent'
      get 'user/gf_license_requests/:id/form', to: 'gf_license_requests#form'
      get 'user/gf_license_consents/:id/document', to: 'gf_license_requests#consent_document'
      get 'user/teams/:id/gf_quota', to: 'gf_license_requests#team_quota'
      get 'admin/gf_license_requests', to: 'admin/gf_license_requests#index'
      post 'admin/gf_license_consents/:id/decide', to: 'admin/gf_license_requests#decide'
      post 'admin/gf_license_consents/:id/review_form', to: 'admin/gf_license_requests#review_form'
      post 'admin/gf_license_requests/:id/close', to: 'admin/gf_license_requests#close'
      post 'admin/gf_license_consents/:id/resend', to: 'admin/gf_license_requests#resend'
      post 'public/gf_consent/view', to: 'public_gf_consents#show'
      post 'public/gf_consent', to: 'public_gf_consents#decide'
      post 'user/players/:id/withdraw_license', to: 'players#withdraw_license_request'
      post 'user/players/:id/reenable_license_request', to: 'players#reenable_license_request'
      get 'user/players/nations', to: 'players#user_get_nations'

      get 'referee/profile', to: 'referee_profile#show'
      put 'referee/profile', to: 'referee_profile#update'

      get 'user/referees/:id', to: 'referees#show'
      get 'referees/search', to: 'referees#search'
      get 'referees/:id/games', to: 'referees#games'

      get  'referee/game_days',                        to: 'referee_game_day_confirmations#index'
      post 'referee/game_days/:game_day_id/confirm',   to: 'referee_game_day_confirmations#confirm'

      get  'referee/availabilities',         to: 'referee_availabilities#index'
      post 'referee/availabilities',         to: 'referee_availabilities#create'
      post 'referee/availabilities/bulk',    to: 'referee_availabilities#bulk_create'
      delete 'referee/availabilities/:id',   to: 'referee_availabilities#destroy'

      get 'referee/clubs', to: 'referee_club_exclusions#clubs'
      post 'referee/change_requests', to: 'referee_change_requests#create'
      delete 'referee/change_requests/:id', to: 'referee_change_requests#destroy'
      post 'referee/club_exclusions/requests', to: 'referee_club_exclusions#create'
      delete 'referee/club_exclusions/requests/:id', to: 'referee_club_exclusions#destroy'

      get 'referee/history/games', to: 'referee_history#games'
      get 'referee/history/tests', to: 'referee_history#tests'
      get 'referee/history/partners', to: 'referee_history#partners'
      get 'referee/history/season_stats', to: 'referee_history#season_stats'

      # Beobachtungsbögen des Schiedsrichtercoaches. Dasselbe Konto in zwei
      # Rollen: als Coach schreiben, als beobachtete Person lesen.
      get  'referee/observations',          to: 'referee_observations#index'
      get  'referee/observations/games',    to: 'referee_observations#games'
      get  'referee/observations/received', to: 'referee_observations#received'
      post 'referee/observations',          to: 'referee_observations#create'
      patch 'referee/observations/:id',     to: 'referee_observations#update'

      # Vereins-Feedback zur eigenen Person, nur als Kennzahlen ab fuenf
      # Rueckmeldungen (siehe RefereeFeedbackSummariesController).
      get 'referee/feedback_summary', to: 'referee_feedback_summaries#show'

      namespace :admin do
        # Streaming-Bereich: die Spiele eines Wochenendes oder eines Spieltags
        # quer über die Ligen, und die Rückmeldung einer angelegten Übertragung.
        get  'streaming/games', to: 'streaming#games'
        post 'streaming/games/:id/broadcast', to: 'streaming#record_broadcast'
        patch 'streaming/games/:id/stream_key_team', to: 'streaming#update_stream_key_team'
        get  'streaming/teams', to: 'streaming#teams'
        put  'streaming/teams/:id', to: 'streaming#update_team'
        get    'streaming/youtube', to: 'streaming#youtube'
        post   'streaming/youtube', to: 'streaming#connect_youtube'
        delete 'streaming/youtube', to: 'streaming#disconnect_youtube'
        get  'streaming/hosts', to: 'streaming#hosts'
        put  'streaming/hosts/:id', to: 'streaming#update_host'
        get  'streaming/settings', to: 'streaming#settings'
        put  'streaming/settings', to: 'streaming#update_settings'
        resources :leagues, only: [] do
          resources :qualifications, only: %i[create update destroy],
                                     controller: 'league_qualifications'
        end
        # Ligagruppen der Navigation je Spielbetrieb (api#1012)
        resources :game_operations, only: [] do
          resources :league_groups, only: %i[index create update destroy]
        end
        resources :referees, only: %i[index show create update destroy] do
          get :games, on: :member
          get :club_stats, on: :member
          get :partners, on: :member
          get :courses, on: :member
          post :merge, on: :member
          post :create_user, on: :member
          delete :destroy_user, on: :member
          get :incorrect_assignments, on: :collection
          get :next_lizenznummer, on: :collection
          post :import_emails, on: :collection
          get :missing_user_count, on: :collection
          post :create_missing_users, on: :collection
          get :feedbacks, on: :member
          resources :observations, only: %i[index], controller: 'referee_observations'
          resources :club_exclusions, only: %i[index create destroy],
                                      controller: 'referee_club_exclusions'
        end
        get 'referee_club_exclusions/clubs', to: 'referee_club_exclusions#clubs'
        resources :referee_club_exclusion_requests, only: %i[index] do
          member do
            post :approve
            post :reject
          end
        end
        resources :referee_change_requests, only: %i[index] do
          member do
            post :approve
            post :reject
          end
        end
        resources :referee_feedbacks, only: %i[update]
        resources :referee_observations, only: %i[update]
        get 'referee_feedback_analytics', to: 'referee_feedback_analytics#index'
        get 'referee_feedback_analytics/export', to: 'referee_feedback_analytics#export'
        get 'referee_observation_report', to: 'referee_observation_reports#index'
        get 'referee_observation_report/export', to: 'referee_observation_reports#export'
        resources :feedback_themes, only: %i[index create update destroy]
        get 'feedback_comments', to: 'feedback_comments#index'
        get 'feedback_comments/stats', to: 'feedback_comments#stats'
        patch 'feedback_comments/:id/themes', to: 'feedback_comments#update'
        resources :proceeding_proposals, only: %i[index show] do
          member do
            post :reject
            post :open
          end
        end
        resources :email_templates, only: %i[index]
        patch 'email_templates', to: 'email_templates#update'
        resources :document_types, only: %i[index create update destroy]
        resources :referee_qualification_types, only: %i[index create update destroy]
        resources :referee_tags, only: %i[index create update destroy]
        resources :referee_license_levels, only: %i[index create update destroy]
        resources :referee_license_suggestion_rules, only: %i[index create update destroy]
        resources :penalty_codes, only: %i[index create update destroy]
        resource :referee_course_settings, only: %i[show update]
        resources :referee_courses, only: %i[index show create update destroy] do
          get :options, on: :collection
          post :submit_results, on: :member
          get :participants, on: :member
          resources :fields, controller: 'referee_course_fields', only: %i[create update destroy]
          resources :registrations, controller: 'referee_course_registrations',
                                    only: %i[index create update destroy]
          resources :leads, controller: 'referee_course_leads', only: %i[create update destroy]
        end
        resources :referee_course_field_templates, only: %i[index create update destroy]
        resources :referee_course_billing_exports, only: %i[index create] do
          get :preview, on: :collection
          get :download, on: :member
        end
        resources :referee_course_licensing, only: %i[index update] do
          post :approve, on: :member
          post :reject, on: :member
          post :approve_many, on: :collection
        end
        resources :referee_course_imports, only: %i[index show create destroy] do
          post :submit, on: :member
        end
        resources :referee_course_results, only: %i[index update] do
          post :discard, on: :member
          post :approve, on: :member
          post :reject, on: :member
        end
        resources :referee_assignments, only: %i[index create update] do
          post :notify, on: :member
          post :publish, on: :member
          get :available, on: :collection
          get :available_coaches, on: :collection
          get :availability, on: :collection
          get :games, on: :collection
          get :clubs, on: :collection
          # Reduzierter Modus (Weg 3, RSK): Vereine der Liga und Speichern von
          # Verein bzw. Freitext am Spiel.
          get :league_clubs, on: :collection
          patch 'games/:game_id/club_assignment', action: :update_club_assignment, on: :collection
          # Coach-Ansetzung im reduzierten Modus (Schalter am Landesverband).
          get :club_coaches, on: :collection
          patch 'games/:game_id/club_coach', action: :update_club_coach, on: :collection
          patch 'games/:game_id/notes', action: :update_notes, on: :collection
        end
        resources :game_days, only: [] do
          get :report_overview, on: :collection
        end
        # Erledigt-Vermerk der SBK in der Arbeitsansicht „Spielberichte".
        post   'games/:game_id/report_review', to: 'game_report_reviews#create'
        get    'games/:game_id/protests/:party/file', to: 'game_protests#file'
        post   'games/:game_id/protests/:party/resend', to: 'game_protests#resend'
        delete 'games/:game_id/report_review', to: 'game_report_reviews#destroy'
        resources :state_associations, only: %i[index show create update destroy] do
          resources :checklist_items, only: %i[create update destroy],
                                      controller: 'state_association_checklist_items'
          resources :releases, only: %i[create destroy],
                               controller: 'state_association_releases' do
            get :candidates, on: :collection
          end
          member do
            post :upload_banner
            delete :banner, action: :delete_banner
            post :upload_logo
            delete :logo, action: :delete_logo
          end
        end
        # Ohne :index -- die Liste kommt weiterhin von
        # 'admin/game_operations' => game_operations#admin_game_operations
        # weiter oben. Die ist nach Rollen gescopt und dient auch allen
        # Auswahlfeldern; eine zweite Liste hier waere entweder eine Dublette
        # oder (weil die aeltere Route zuerst greift) eine tote Route.
        resources :game_operations, only: %i[show create update destroy]
        resources :api_keys, only: %i[index create update destroy] do
          get :usage, on: :member
          # Zugriffe anonymer Website-Besucher (PublicSessionUsage)
          get :public_usage, on: :collection
        end
        resources :api_key_applications, only: %i[index] do
          member do
            post :approve
            post :reject
            post :resend_reveal
          end
        end
        resources :email_logs, only: [:index] do
          collection { post :send_test }
        end
        resources :licenses, only: [:index]
        resources :player_change_requests, only: %i[index create] do
          member do
            patch :approve
            patch :reject
          end
        end
        resources :transfer_requests, only: %i[index show create] do
          collection do
            get :incoming
            get :search_player
            # Links aus der Mail an die Person. GET entscheidet nichts (Mail-
            # Scanner rufen Links vorab ab): player_approve/player_reject leiten
            # nur auf die Bestaetigungsseite weiter, die Vorschau zeigt, worum
            # es geht, erst POST stimmt zu oder lehnt ab.
            get :player_approve
            get :player_reject
            get :player_confirmation, action: :player_confirmation_preview
            post :player_confirmation
            post :direct_assign
          end
          member do
            patch :approve_club
            post :resend_player_confirmation
            patch :reject_club
            patch :approve_lv
            patch :reject_lv
            patch :execute
            patch :revoke
            patch :withdraw
            patch :cancel
          end
        end
        resources :users, only: %i[index show create update destroy] do
          member do
            post :trigger_password_reset
            post :add_role
            delete :remove_role
            post :archive
            post :unarchive
          end
        end
        # Ansprechpersonen der Vereine und Mannschaften der laufenden Saison.
        get 'contacts', to: 'contacts#index'
        # Spielerdaten-Rangliste (Verein und Landesverband, #465). Bewusst hier und
        # nicht bei den flachen admin/players/*-Routen weiter oben: Die enden auf
        # get 'admin/players/:id', und ein neues Wortsegment davor waere dort eine
        # Frage der Reihenfolge statt einer eigenen Route.
        get 'player_statistics', to: 'player_statistics#index'
        # Derselbe Blick ungeblaettert, fuer den CSV-Export der Oberflaeche.
        get 'player_statistics/export', to: 'player_statistics#export'
        resource :analytics, only: [:show]
        # Sperrliste der Admin-Seite "System" (BlockedIp).
        resources :blocked_ips, only: %i[index create destroy]
        get 'system_health',         to: 'system_health#show'
        get 'system_health/summary', to: 'system_health#summary'
        resources :arenas, only: %i[index create update destroy] do
          member { post :merge }
        end
        get  'settings/seasons',        to: 'settings#seasons'
        get  'settings/deadlines',      to: 'deadlines#index'
        put  'settings/deadlines',      to: 'deadlines#update'
        post 'settings/seasons',        to: 'settings#create_season'
        patch 'settings/current_season', to: 'settings#update_season'
        get 'settings/season_switch_preview', to: 'settings#season_switch_preview'
        get 'age_classes', to: 'age_classes#index'
        get 'settings/gf_requests', to: 'gf_request_settings#show'
        put 'settings/gf_requests', to: 'gf_request_settings#update'
        get 'age_classes/check', to: 'age_classes#check'
        put 'age_classes', to: 'age_classes#update'
        get 'leagues/:league_id/eligibility_grants', to: 'round_eligibility_grants#index'
        post 'leagues/:league_id/eligibility_grants', to: 'round_eligibility_grants#create'
        delete 'leagues/:league_id/eligibility_grants/:id', to: 'round_eligibility_grants#destroy'
      end

      namespace :vm do
        resources :referees, only: %i[index show] do
          get :games, on: :member
        end
      end

      get 'state_associations', to: 'state_associations#index'

      get 'transfers/public', to: 'players#transfers_public'

      # Was heute übertragen wird. Gewöhnlicher öffentlicher Abruf mit
      # X-Api-Key oder Cookie, samt der üblichen Verzögerung für
      # Zwischenstände – nicht zu verwechseln mit dem spieltagsgebundenen
      # Overlay-Token weiter unten.
      get 'live_streams', to: 'live_streams#index'

      get 'public/license_list', to: 'public_license_list#show'
      get 'public/secretary', to: 'public_secretary#show'
      post 'public/secretary/redeem', to: 'public_secretary#redeem'

      post 'user/game_days/:game_day_id/secretary_link', to: 'game_day_secretary_links#create'
      get  'user/game_days/:game_day_id/secretary_link', to: 'game_day_secretary_links#show'
      get  'user/secretary_game_days',                   to: 'game_day_secretary_links#index'
      get  'user/secretary_game_days/season',            to: 'game_day_secretary_links#season'

      # Livestream-Overlays: Datenquelle der OBS-Browser-Quellen und des
      # Steuer-Docks (nur Token, keine Anmeldung, siehe
      # PublicOverlayController), dazu die Ausgabe des Tokens im Spielbericht.
      get  'public/overlay/live',     to: 'public_overlay#live'
      get  'public/overlay/game_day', to: 'public_overlay#game_day'
      post 'public/overlay/state',    to: 'public_overlay#set_state'
      # Ligaweite Vollbilder. Ohne league_id-Parameter, die Liga kommt allein
      # aus dem Spieltag des Tokens.
      get  'public/overlay/table',    to: 'public_overlay#table'
      get  'public/overlay/scorer',   to: 'public_overlay#scorer'
      get  'public/overlay/schedule', to: 'public_overlay#schedule'
      get  'public/overlay/form',     to: 'public_overlay#form'
      get  'public/overlay/upcoming', to: 'public_overlay#upcoming'

      post   'user/game_days/:game_day_id/overlay_link', to: 'game_day_overlay_links#create'
      get    'user/game_days/:game_day_id/overlay_link', to: 'game_day_overlay_links#show'
      delete 'user/game_days/:game_day_id/overlay_link', to: 'game_day_overlay_links#destroy'
      # Lesetoken eines Vereins fuer eigene Overlays (feedback#82), je Mannschaft
      # aufgerufen, gespeichert je Verein und Spieltag.
      post   'user/game_days/:game_day_id/teams/:team_id/overlay_read_link', to: 'game_day_overlay_read_links#create'
      get    'user/game_days/:game_day_id/teams/:team_id/overlay_read_link', to: 'game_day_overlay_read_links#show'
      delete 'user/game_days/:game_day_id/teams/:team_id/overlay_read_link', to: 'game_day_overlay_read_links#destroy'

      # Seite „Meine Aufgaben“: offene Vorgänge je Art, nur Anzahl und Alter
      get 'user/tasks', to: 'user_tasks#index'

      get  'user/team_game_days',                                     to: 'team_game_day_confirmations#index'
      post 'user/team_game_days/:game_day_id/teams/:team_id/confirm', to: 'team_game_day_confirmations#confirm'

      get  'user/referee_feedbacks', to: 'user_referee_feedbacks#index'
      post 'user/referee_feedbacks', to: 'user_referee_feedbacks#create'
      post   'user/referee_feedbacks/dismissal', to: 'user_referee_feedbacks#dismiss'
      delete 'user/referee_feedbacks/dismissal', to: 'user_referee_feedbacks#restore'

      # Schiedsrichterkurse: Schiri-Portal, Verein, Einwilligung Erziehungsberechtigte
      get    'referee/courses',                  to: 'referee_courses_portal#index'
      post   'referee/courses/:id/registration', to: 'referee_courses_portal#register'
      patch  'referee/courses/:id/registration', to: 'referee_courses_portal#update_registration'
      delete 'referee/courses/:id/registration', to: 'referee_courses_portal#cancel'
      get    'club/referee_courses',                                 to: 'club_referee_courses#index'
      get    'club/referee_courses/referees',                        to: 'club_referee_courses#referees'
      post   'club/referee_courses/:id/registrations',               to: 'club_referee_courses#register'
      delete 'club/referee_courses/registrations/:registration_id',  to: 'club_referee_courses#cancel'
      post   'club/referee_courses/registrations/:registration_id/confirm', to: 'club_referee_courses#confirm'
      post   'club/referee_courses/registrations/:registration_id/decline', to: 'club_referee_courses#decline'
      get    'public/referee_courses',                    to: 'public_referee_courses#index'
      get    'public/referee_courses/clubs',              to: 'public_referee_courses#clubs'
      get    'public/referee_courses/:id',                to: 'public_referee_courses#show'
      post   'public/referee_courses/:id/registrations',  to: 'public_referee_courses#register'
      get    'public/course_registrations/confirm/:token', to: 'public_course_registrations#show_confirm'
      post   'public/course_registrations/confirm/:token', to: 'public_course_registrations#confirm'
      get    'public/course_registrations/claim/:token',   to: 'public_course_registrations#show_claim'
      post   'public/course_registrations/claim/:token',   to: 'public_course_registrations#claim'
      get    'public/course_registrations/cancel/:token',  to: 'public_course_registrations#show_cancel'
      post   'public/course_registrations/cancel/:token',  to: 'public_course_registrations#cancel'
      get    'public/course_guardian_consents/:token', to: 'public_course_guardian_consents#show'
      post   'public/course_guardian_consents/:token', to: 'public_course_guardian_consents#create'
      # Kursleitung: „Meine Kurse" (CourseLeadCoursesController)
      get   'course_lead/courses',     to: 'course_lead_courses#index'
      get   'course_lead/courses/:id', to: 'course_lead_courses#show'
      patch 'course_lead/courses/:id/registrations/:registration_id', to: 'course_lead_courses#update_registration'
      get   'user/referee_feedback_settings',     to: 'user_referee_feedback_settings#index'
      patch 'user/referee_feedback_settings/:id', to: 'user_referee_feedback_settings#update'

      # Abgabe ohne Anmeldung über Einmal-Link (Kapitän*in / Feedback-Kontakt).
      get  'referee_feedback_invitations/:token', to: 'referee_feedback_invitations#show'
      post 'referee_feedback_invitations/:token', to: 'referee_feedback_invitations#create'

      # Upload des Protestformulars ohne Anmeldung über den Link an die
      # Protestpartei (GameProtestInviter).
      get  'protests/:token', to: 'protests#show'
      post 'protests/:token', to: 'protests#create'

      # Öffentlicher Antrag auf einen API-Zugang, ohne Anmeldung. Der Abhol-Link
      # zeigt den genehmigten Key genau einmal an; GET prüft nur den Zustand,
      # erst POST erzeugt und zeigt ihn (Mail-Scanner rufen Links vorab ab).
      get  'api_terms_version', to: 'api_key_applications#terms_version'
      post 'api_key_applications', to: 'api_key_applications#create'
      get  'api_key_applications/reveal/:token', to: 'api_key_applications#show_reveal'
      post 'api_key_applications/reveal', to: 'api_key_applications#reveal'

      # Anonyme Sitzung der eigenen Website, Ersatz für den Frontend-Key im
      # Bundle (PublicSession).
      post 'public_session', to: 'public_sessions#create'

      # Kein :index – GET /api/v2/games lieferte per Game.all die komplette
      # Spieltabelle ohne Filter und ohne Grenze (siehe GamesController).
      resources :games, except: [:index] do
        collection do
          # Hallen-Belegungskonflikte für ein (geplantes) Spiel prüfen, ohne zu speichern.
          get :scheduling_conflicts
        end
        # Tabletmodus (api#816): Schüsse, Verknüpfung mit Toren, öffentliche Statistik.
        member do
          get    'shots', to: 'game_shots#index'
          post   'shots', to: 'game_shots#create'
          patch  'shots/:client_uuid', to: 'game_shots#update'
          delete 'shots/:client_uuid', to: 'game_shots#destroy'
          post   'shots/:client_uuid/link', to: 'game_shots#link'
          put    'tablet_capture', to: 'game_shots#tablet_capture'
          get    'detailed_stats', to: 'game_shots#detailed_stats'
          get    'highlights', to: 'game_shots#highlights'
          post   'tablet_feedback', to: 'game_shots#feedback'
          # Kalibrierung und Szenenauswahl (fe#560)
          post   'highlight_request', to: 'highlight_editor#request_link'
          get    'highlight_editor', to: 'highlight_editor#show'
          put    'highlight_editor', to: 'highlight_editor#update'
        end
      end
      # Mail-Link zum Kalibrieren und Auswählen der Highlights (fe#560), Token
      # im Query-String.
      get 'highlight_editor', to: 'highlight_editor#show_by_token'
      put 'highlight_editor', to: 'highlight_editor#update_by_token'
      # Serverzeit für den Uhrenabgleich des Tablets, ganz offen.
      get 'server_time', to: 'server_time#show'
      resources :game_days

      get 'init', to: 'settings#init'
      get 'version', to: 'version#show'

      # POST, nicht GET: beide aendern Daten, und CSRF-Schutz greift bei GET nicht.
      post 'admin/fixer/players/:id/fix_double_license', to: 'players#handle_license_doublication'
      post 'admin/fixer/games/:id/reopen', to: 'games#reopen_game'
    end
  end

  post 'login' => 'sessions#login'

  # ActiveStorage: nur die lesenden Routen der Engine (draw_routes = false, siehe
  # config/application.rb). Uebernommen aus activestorage 8.1 config/routes.rb mit
  # denselben Namen, damit rails_blob_url, rails_storage_proxy_path, url_for(variant)
  # und die Disk-Service-URLs unveraendert funktionieren. Bewusst weggelassen:
  # PUT disk/:encoded_token und POST direct_uploads (Direct Upload, nicht genutzt).
  # Bei einem Rails-Update mit der Engine-Datei abgleichen.
  scope ActiveStorage.routes_prefix do
    get '/blobs/redirect/:signed_id/*filename' => 'active_storage/blobs/redirect#show', as: :rails_service_blob
    get '/blobs/proxy/:signed_id/*filename' => 'active_storage/blobs/proxy#show', as: :rails_service_blob_proxy
    get '/blobs/:signed_id/*filename' => 'active_storage/blobs/redirect#show'

    get '/representations/redirect/:signed_blob_id/:variation_key/*filename' =>
          'active_storage/representations/redirect#show', as: :rails_blob_representation
    get '/representations/proxy/:signed_blob_id/:variation_key/*filename' =>
          'active_storage/representations/proxy#show', as: :rails_blob_representation_proxy
    get '/representations/:signed_blob_id/:variation_key/*filename' => 'active_storage/representations/redirect#show'

    get '/disk/:encoded_key/*filename' => 'active_storage/disk#show', as: :rails_disk_service
  end

  direct :rails_representation do |representation, options|
    route_for(ActiveStorage.resolve_model_to_route, representation, options)
  end

  resolve('ActiveStorage::Variant') { |variant, options| route_for(ActiveStorage.resolve_model_to_route, variant, options) }
  resolve('ActiveStorage::VariantWithRecord') do |variant, options|
    route_for(ActiveStorage.resolve_model_to_route, variant, options)
  end
  resolve('ActiveStorage::Preview') { |preview, options| route_for(ActiveStorage.resolve_model_to_route, preview, options) }

  direct :rails_blob do |blob, options|
    route_for(ActiveStorage.resolve_model_to_route, blob, options)
  end

  resolve('ActiveStorage::Blob') { |blob, options| route_for(ActiveStorage.resolve_model_to_route, blob, options) }
  resolve('ActiveStorage::Attachment') do |attachment, options|
    route_for(ActiveStorage.resolve_model_to_route, attachment.blob, options)
  end

  direct :rails_storage_proxy do |model, options|
    expires_in = options.delete(:expires_in) { ActiveStorage.urls_expire_in }
    expires_at = options.delete(:expires_at)

    if model.respond_to?(:signed_id)
      route_for(:rails_service_blob_proxy, model.signed_id(expires_in: expires_in, expires_at: expires_at),
                model.filename, options)
    else
      route_for(:rails_blob_representation_proxy, model.blob.signed_id(expires_in: expires_in, expires_at: expires_at),
                model.variation.key, model.blob.filename, options)
    end
  end

  direct :rails_storage_redirect do |model, options|
    expires_in = options.delete(:expires_in) { ActiveStorage.urls_expire_in }
    expires_at = options.delete(:expires_at)

    if model.respond_to?(:signed_id)
      route_for(:rails_service_blob, model.signed_id(expires_in: expires_in, expires_at: expires_at),
                model.filename, options)
    else
      route_for(:rails_blob_representation, model.blob.signed_id(expires_in: expires_in, expires_at: expires_at),
                model.variation.key, model.blob.filename, options)
    end
  end

  # For details on the DSL available within this file, see http://guides.rubyonrails.org/routing.html
end
