# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[7.2].define(version: 2027_01_02_160000) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "plpgsql"

  create_table "active_storage_attachments", force: :cascade do |t|
    t.string "name", null: false
    t.string "record_type", null: false
    t.bigint "record_id", null: false
    t.bigint "blob_id", null: false
    t.datetime "created_at", null: false
    t.index ["blob_id"], name: "index_active_storage_attachments_on_blob_id"
    t.index ["record_type", "record_id", "name", "blob_id"], name: "index_active_storage_attachments_uniqueness", unique: true
  end

  create_table "active_storage_blobs", force: :cascade do |t|
    t.string "key", null: false
    t.string "filename", null: false
    t.string "content_type"
    t.text "metadata"
    t.string "service_name", null: false
    t.bigint "byte_size", null: false
    t.string "checksum"
    t.datetime "created_at", null: false
    t.index ["key"], name: "index_active_storage_blobs_on_key", unique: true
  end

  create_table "active_storage_variant_records", force: :cascade do |t|
    t.bigint "blob_id", null: false
    t.string "variation_digest", null: false
    t.index ["blob_id", "variation_digest"], name: "index_active_storage_variant_records_uniqueness", unique: true
  end

  create_table "age_classes", force: :cascade do |t|
    t.string "key", null: false, comment: "Erstes Wort von leagues.age_group, z. B. U19, Herren, Ü30"
    t.string "kind", default: "none", null: false, comment: "born_from = Höchstalter („geboren ab“), born_until = Mindestalter („geboren bis“), none"
    t.integer "years"
    t.string "reference_day", default: "01-01", null: false, comment: "MM-DD im Jahr (Saisonstart − Jahre)"
    t.integer "female_overage_years"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["key"], name: "index_age_classes_on_key", unique: true
  end

  create_table "api_key_applications", force: :cascade do |t|
    t.boolean "commercial", default: false, null: false
    t.string "organisation", null: false
    t.string "contact_name", null: false, comment: "Vertreten durch"
    t.string "email", null: false
    t.text "address"
    t.text "project_description", null: false
    t.text "purpose", null: false
    t.string "project_url"
    t.string "status", default: "pending", null: false
    t.string "terms_version", null: false
    t.datetime "accepted_terms_at", null: false
    t.string "accepted_terms_ip"
    t.text "decision_note"
    t.integer "decided_by", comment: "User-ID der entscheidenden Person"
    t.datetime "decided_at"
    t.bigint "api_key_id"
    t.string "reveal_token_digest"
    t.datetime "reveal_token_expires_at"
    t.datetime "key_revealed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["api_key_id"], name: "index_api_key_applications_on_api_key_id"
    t.index ["email", "organisation"], name: "index_api_key_applications_pending_unique", unique: true, where: "((status)::text = 'pending'::text)"
    t.index ["email"], name: "index_api_key_applications_on_email"
    t.index ["reveal_token_digest"], name: "index_api_key_applications_on_reveal_token_digest", unique: true
    t.index ["status"], name: "index_api_key_applications_on_status"
  end

  create_table "api_key_usages", force: :cascade do |t|
    t.bigint "api_key_id", null: false
    t.date "date", null: false
    t.string "endpoint", null: false, comment: "controller#action, z. B. leagues#schedule"
    t.integer "count", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["api_key_id", "date", "endpoint"], name: "index_api_key_usages_unique", unique: true
    t.index ["api_key_id"], name: "index_api_key_usages_on_api_key_id"
    t.index ["date"], name: "index_api_key_usages_on_date"
  end

  create_table "api_keys", force: :cascade do |t|
    t.string "name", null: false
    t.string "key_digest", null: false
    t.boolean "active", default: true, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "last_used_at"
    t.integer "rate_limit", comment: "Max requests per minute; nil = unlimited"
    t.boolean "realtime", default: false, null: false
    t.string "features", default: [], null: false, comment: "Freigegebene Zusatzpakete, siehe ApiKey::FEATURES", array: true
    t.index ["key_digest"], name: "index_api_keys_on_key_digest", unique: true
  end

  create_table "arenas", force: :cascade do |t|
    t.string "name"
    t.string "city"
    t.string "street"
    t.string "housenumber"
    t.string "postcode"
    t.string "address"
    t.string "schedule_item"
    t.boolean "active", default: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
  end

  create_table "blocked_ips", force: :cascade do |t|
    t.string "ip", null: false
    t.string "reason", null: false
    t.integer "created_by"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["ip"], name: "index_blocked_ips_on_ip", unique: true
  end

  create_table "clubs", force: :cascade do |t|
    t.string "name"
    t.string "short_name"
    t.string "long_name"
    t.string "city"
    t.string "state"
    t.string "postcode"
    t.bigint "created_by"
    t.bigint "updated_by"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "state_association_id"
    t.string "contact_email"
    t.datetime "deactivated_at"
    t.bigint "deactivated_by"
    t.integer "notify_excluded_user_ids", default: [], null: false, array: true
    t.boolean "team_managers_manage_players", default: false, null: false, comment: "Wenn true: Teammanager dieses Vereins duerfen Spieler anlegen, deaktivieren und reaktivieren"
    t.string "street"
    t.string "house_number"
    t.boolean "stream_default_unlisted", default: false, null: false
  end

  create_table "daily_metrics", force: :cascade do |t|
    t.date "date", null: false
    t.string "metric_key", null: false
    t.integer "count", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["date", "metric_key"], name: "index_daily_metrics_on_date_and_metric_key", unique: true
  end

  create_table "document_types", force: :cascade do |t|
    t.string "key", null: false
    t.string "name", null: false
    t.text "description"
    t.bigint "game_operation_id"
    t.string "validity", default: "once", null: false
    t.integer "required_below_age"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "required_from_birth_year"
    t.index ["game_operation_id", "name"], name: "index_document_types_on_game_operation_id_and_name", unique: true
    t.index ["key"], name: "index_document_types_on_key", unique: true
  end

  create_table "email_logs", force: :cascade do |t|
    t.string "recipient", null: false
    t.string "cc"
    t.string "subject", null: false
    t.string "mailer_action"
    t.datetime "sent_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["sent_at"], name: "index_email_logs_on_sent_at"
  end

  create_table "email_templates", force: :cascade do |t|
    t.string "mailer_class", null: false, comment: "z. B. RefereeMailer"
    t.string "action_name", null: false, comment: "z. B. published_assignment_notification"
    t.string "locale", default: "de", null: false
    t.string "subject"
    t.text "body", comment: "Optionaler HTML-Body mit {{platzhalter}}; leer = Code-Default (ERB-View)"
    t.string "from_address"
    t.string "reply_to_address"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["mailer_class", "action_name", "locale"], name: "index_email_templates_on_key", unique: true
  end

  create_table "feedback_theme_taggings", force: :cascade do |t|
    t.bigint "referee_feedback_id", null: false
    t.bigint "feedback_theme_id", null: false
    t.bigint "tagged_by_user_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["feedback_theme_id"], name: "index_feedback_theme_taggings_on_feedback_theme_id"
    t.index ["referee_feedback_id", "feedback_theme_id"], name: "index_feedback_theme_taggings_on_feedback_and_theme", unique: true
    t.index ["referee_feedback_id"], name: "index_feedback_theme_taggings_on_referee_feedback_id"
  end

  create_table "feedback_themes", force: :cascade do |t|
    t.string "name", null: false
    t.string "color"
    t.integer "position"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["name"], name: "index_feedback_themes_on_name", unique: true
  end

  create_table "game_day_overlay_links", force: :cascade do |t|
    t.bigint "game_day_id", null: false
    t.bigint "created_by_id", null: false
    t.string "token_digest", null: false
    t.datetime "expires_at", null: false
    t.jsonb "state", default: {}, null: false
    t.datetime "state_updated_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "valid_from", comment: "Beginn des Gueltigkeitsfensters (72 h vor dem Spieltag). NULL = gilt ab Ausgabe (Altbestand)."
    t.index ["created_by_id"], name: "index_game_day_overlay_links_on_created_by_id"
    t.index ["game_day_id"], name: "index_game_day_overlay_links_on_game_day_id", unique: true
    t.index ["token_digest"], name: "index_game_day_overlay_links_on_token_digest", unique: true
  end

  create_table "game_day_overlay_read_links", force: :cascade do |t|
    t.bigint "game_day_id", null: false
    t.bigint "club_id", null: false
    t.bigint "created_by_id", null: false
    t.string "token_digest", null: false
    t.datetime "valid_from"
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["club_id"], name: "index_game_day_overlay_read_links_on_club_id"
    t.index ["created_by_id"], name: "index_game_day_overlay_read_links_on_created_by_id"
    t.index ["game_day_id", "club_id"], name: "index_game_day_overlay_read_links_on_game_day_id_and_club_id", unique: true
    t.index ["token_digest"], name: "index_game_day_overlay_read_links_on_token_digest", unique: true
  end

  create_table "game_day_referee_confirmations", force: :cascade do |t|
    t.bigint "game_day_id", null: false
    t.bigint "referee_id", null: false
    t.datetime "confirmed_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "properly_conducted", default: true, null: false
    t.jsonb "checklist_answers", default: [], null: false
    t.text "comment"
    t.index ["game_day_id", "referee_id"], name: "index_game_day_referee_confirmations_unique", unique: true
    t.index ["game_day_id"], name: "index_game_day_referee_confirmations_on_game_day_id"
    t.index ["referee_id"], name: "index_game_day_referee_confirmations_on_referee_id"
  end

  create_table "game_day_secretary_link_game_days", force: :cascade do |t|
    t.bigint "game_day_secretary_link_id", null: false
    t.bigint "game_day_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["game_day_id"], name: "index_secretary_link_game_days_on_game_day_id"
    t.index ["game_day_secretary_link_id", "game_day_id"], name: "index_secretary_link_game_days_unique", unique: true
    t.index ["game_day_secretary_link_id"], name: "index_secretary_link_game_days_on_link_id"
  end

  create_table "game_day_secretary_links", force: :cascade do |t|
    t.bigint "created_by_id", null: false
    t.string "token_digest", null: false
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "code_digest"
    t.string "code_salt"
    t.datetime "valid_from", comment: "Beginn des Gueltigkeitsfensters (72 h vor dem Spieltag). NULL = gilt ab Ausgabe (Altbestand)."
    t.index ["code_digest"], name: "index_game_day_secretary_links_on_code_digest", unique: true
    t.index ["created_by_id"], name: "index_game_day_secretary_links_on_created_by_id"
    t.index ["token_digest"], name: "index_game_day_secretary_links_on_token_digest", unique: true
  end

  create_table "game_day_team_confirmations", force: :cascade do |t|
    t.bigint "game_day_id", null: false
    t.bigint "team_id", null: false
    t.datetime "confirmed_at", null: false
    t.boolean "properly_conducted", default: true, null: false
    t.jsonb "checklist_answers", default: [], null: false
    t.bigint "confirmed_by_user_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.text "comment"
    t.index ["game_day_id", "team_id"], name: "index_game_day_team_confirmations_unique", unique: true
    t.index ["game_day_id"], name: "index_game_day_team_confirmations_on_game_day_id"
    t.index ["team_id"], name: "index_game_day_team_confirmations_on_team_id"
  end

  create_table "game_days", force: :cascade do |t|
    t.bigint "league_id"
    t.bigint "arena_id"
    t.bigint "club_id"
    t.integer "number"
    t.string "date"
    t.bigint "created_by"
    t.bigint "updated_by"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "host_notified_at"
    t.string "legacy_ref"
    t.datetime "team_confirmation_notified_at"
    t.datetime "scan_reminder_sent_at"
    t.integer "scan_reminder_attempts", default: 0, null: false
    t.string "stage", comment: "Phase (#1007): round, round_of_16, quarterfinal, semifinal, final; leer = N. Spieltag"
    t.index ["arena_id"], name: "index_game_days_on_arena_id"
    t.index ["club_id"], name: "index_game_days_on_club_id"
    t.index ["date"], name: "index_game_days_on_date"
    t.index ["league_id", "number"], name: "index_game_days_on_league_id_and_number"
    t.index ["legacy_ref"], name: "index_game_days_on_legacy_ref", unique: true, where: "(legacy_ref IS NOT NULL)"
  end

  create_table "game_operations", force: :cascade do |t|
    t.string "name"
    t.string "short_name"
    t.string "path"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "state_association_id"
    t.string "banner_link_url"
    t.boolean "national", default: false, null: false
    t.index ["state_association_id"], name: "index_game_operations_on_state_association_id"
  end

  create_table "game_protests", force: :cascade do |t|
    t.bigint "game_id", null: false
    t.string "party", null: false
    t.string "token_digest", null: false
    t.jsonb "recipients", default: [], null: false, comment: "Adressen, an die der Upload-Link ging (leer = keine Adresse gefunden)"
    t.datetime "invited_at"
    t.datetime "submitted_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["game_id", "party"], name: "index_game_protests_on_game_id_and_party", unique: true
    t.index ["token_digest"], name: "index_game_protests_on_token_digest", unique: true
  end

  create_table "game_referee_reports", force: :cascade do |t|
    t.bigint "game_id", null: false
    t.bigint "uploaded_by_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["game_id"], name: "index_game_referee_reports_on_game_id", unique: true
    t.index ["uploaded_by_id"], name: "index_game_referee_reports_on_uploaded_by_id"
  end

  create_table "game_scans", force: :cascade do |t|
    t.bigint "game_id", null: false
    t.bigint "uploaded_by_id"
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["game_id"], name: "index_game_scans_on_game_id", unique: true
    t.index ["uploaded_by_id"], name: "index_game_scans_on_uploaded_by_id"
  end

  create_table "game_shots", force: :cascade do |t|
    t.bigint "game_id", null: false
    t.string "client_uuid", null: false, comment: "Vom Tablet vergeben, macht das Nachreichen idempotent"
    t.string "team", comment: "home / guest: das schießende bzw. den Freischlag ausführende Team"
    t.integer "period", null: false
    t.string "game_time", comment: "Spielzeit m:ss wie bei den Ereignissen"
    t.datetime "tapped_at", null: false, comment: "Erstes Antippen, Serverzeit (um die Abweichung der Geräteuhr korrigiert)"
    t.decimal "x", precision: 6, scale: 5, comment: "Ganzes Feld Bande zu Bande: 0 hinter dem eigenen Tor, 1 hinter dem gegnerischen (Angriffsrichtung)"
    t.decimal "y", precision: 6, scale: 5, comment: "0 linke, 1 rechte Seitenbande aus Sicht des Angreifers"
    t.string "result", comment: "goal / saved / missed / blocked, leer bei Freischlägen"
    t.bigint "shooter_player_id"
    t.bigint "goalkeeper_player_id", comment: "Torhüter des verteidigenden Teams"
    t.integer "event_id", comment: "id des verknüpften Tores in games.events"
    t.integer "created_by"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "kind", default: "shot", null: false, comment: "shot / free_hit / mark"
    t.boolean "from_free_hit", default: false, null: false, comment: "Schuss aus einem Freischlag (am Tablet geschaltet)"
    t.boolean "in_highlights", default: true, null: false, comment: "Szene erscheint in den öffentlichen Highlights"
    t.boolean "from_penalty_shot", default: false, null: false, comment: "Strafschuss (am Tablet geschaltet)"
    t.boolean "empty_net", default: false, null: false, comment: "Schuss aufs leere Tor: Gegner ohne Torhüter"
    t.boolean "extra_attacker", default: false, null: false, comment: "Schießendes Team ohne eigenen Torhüter (6 gegen 5)"
    t.index ["client_uuid"], name: "index_game_shots_on_client_uuid", unique: true
    t.index ["game_id", "tapped_at"], name: "index_game_shots_on_game_id_and_tapped_at"
  end

  create_table "games", force: :cascade do |t|
    t.bigint "game_day_id"
    t.bigint "home_team_id"
    t.bigint "guest_team_id"
    t.string "game_number"
    t.string "start_time"
    t.string "actual_start_time"
    t.string "game_status"
    t.string "ingame_status"
    t.integer "forfait", default: 0
    t.boolean "overtime", default: false
    t.boolean "overflow", default: false
    t.boolean "protest", default: false
    t.boolean "special_event", default: false
    t.boolean "playoff", default: false
    t.integer "audience"
    t.string "group_identifier"
    t.string "series_title"
    t.string "series_number"
    t.string "home_team_filling_rule"
    t.string "home_team_filling_parameter"
    t.string "guest_team_filling_rule"
    t.string "guest_team_filling_parameter"
    t.string "nominated_referee_string"
    t.integer "referee_ids", default: [], array: true
    t.string "referee1_string"
    t.string "referee2_string"
    t.boolean "referee1_signed", default: false
    t.boolean "referee2_signed", default: false
    t.string "time_keeper_string"
    t.boolean "time_keeper_signed", default: false
    t.string "record_keeper_string"
    t.boolean "record_keeper_signed", default: false
    t.boolean "home_captain_signed", default: false
    t.boolean "guest_captain_signed", default: false
    t.string "home_timeout_string"
    t.string "guest_timeout_string"
    t.string "live_stream_link"
    t.string "vod_link"
    t.string "notice_type"
    t.string "notice_string"
    t.text "record_comment"
    t.jsonb "events", default: []
    t.jsonb "players", default: {}
    t.jsonb "starting_players", default: {}
    t.jsonb "home_team_coaches", default: []
    t.jsonb "guest_team_coaches", default: []
    t.jsonb "awards", default: {}
    t.boolean "legacy", default: false
    t.bigint "created_by"
    t.bigint "updated_by"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "started", default: false
    t.boolean "ended", default: false
    t.boolean "game_ended", default: false
    t.datetime "record_created_at"
    t.datetime "record_updated_at"
    t.bigint "record_created_by"
    t.bigint "record_updated_by"
    t.integer "nominated_referee_ids", default: [], array: true
    t.jsonb "checklist_answers", default: []
    t.string "checklist_veto_token_digest"
    t.datetime "checklist_veto_submitted_at"
    t.jsonb "checklist_veto_answers", default: []
    t.text "special_event_string"
    t.datetime "match_record_closed_at"
    t.string "legacy_ref"
    t.datetime "referee_feedback_notified_at"
    t.integer "officiating_referee_ids", default: [], array: true
    t.text "referee_notes"
    t.datetime "referee_notes_updated_at"
    t.bigint "referee_notes_updated_by"
    t.boolean "person_level_assignment", default: false, null: false
    t.integer "forfait_home_goals"
    t.integer "forfait_guest_goals"
    t.datetime "tablet_capture_at", comment: "Erster im Tabletmodus erfasster Schuss"
    t.boolean "tablet_shots_complete", comment: "Beim Abschluss erfragt: Schüsse vollständig erfasst?"
    t.datetime "report_reviewed_at"
    t.integer "report_reviewed_by_user_id"
    t.text "report_review_comment"
    t.jsonb "protest_parties", default: [], null: false, comment: "Protestparteien: host, home, guest, referees, other"
    t.bigint "stream_key_team_id"
    t.integer "decides_place", comment: "Platzierungsspiel: Platz des Siegers, der Verlierer erhält den nächsten (#998)"
    t.index ["checklist_veto_token_digest"], name: "index_games_on_checklist_veto_token_digest", unique: true, where: "(checklist_veto_token_digest IS NOT NULL)"
    t.index ["game_day_id"], name: "index_games_on_game_day_id"
    t.index ["guest_team_id"], name: "index_games_on_guest_team_id"
    t.index ["home_team_id"], name: "index_games_on_home_team_id"
    t.index ["legacy_ref"], name: "index_games_on_legacy_ref", unique: true, where: "(legacy_ref IS NOT NULL)"
    t.index ["officiating_referee_ids"], name: "index_games_on_officiating_referee_ids", using: :gin
    t.index ["players"], name: "index_games_on_players", using: :gin
    t.index ["referee_ids"], name: "index_games_on_referee_ids", using: :gin
  end

  create_table "gf_license_consents", force: :cascade do |t|
    t.bigint "gf_license_request_id", null: false
    t.string "party", null: false
    t.integer "club_id"
    t.integer "game_operation_id"
    t.string "status", default: "pending", null: false
    t.string "email"
    t.string "token_digest"
    t.string "via"
    t.datetime "decided_at"
    t.integer "decided_by"
    t.string "reason"
    t.datetime "last_sent_at"
    t.string "last_sent_to"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "email_changed_at"
    t.integer "email_changed_by"
    t.string "signer_name"
    t.string "second_signer_name"
    t.string "custody"
    t.string "document_status"
    t.datetime "document_uploaded_at"
    t.datetime "document_reviewed_at"
    t.integer "document_reviewed_by"
    t.string "document_reject_reason"
    t.index ["gf_license_request_id"], name: "index_gf_license_consents_on_gf_license_request_id"
    t.index ["party", "status"], name: "index_gf_license_consents_on_party_and_status"
    t.index ["token_digest"], name: "index_gf_license_consents_on_token_digest", unique: true
  end

  create_table "gf_license_pair_events", force: :cascade do |t|
    t.bigint "gf_license_pair_id", null: false
    t.string "kind", null: false
    t.string "erst_license_id"
    t.string "zweit_license_id"
    t.string "entry_id", null: false
    t.integer "created_by"
    t.integer "game_operation_id"
    t.string "reason"
    t.jsonb "data", default: {}, null: false
    t.datetime "created_at", null: false
    t.string "reclassified_as"
    t.string "reclassified_reason"
    t.integer "reclassified_by"
    t.datetime "reclassified_at"
    t.string "reclassified_entry_id"
    t.index ["entry_id"], name: "index_gf_license_pair_events_on_entry_id", unique: true
    t.index ["gf_license_pair_id"], name: "index_gf_license_pair_events_on_gf_license_pair_id"
  end

  create_table "gf_license_pairs", force: :cascade do |t|
    t.integer "player_id", null: false
    t.integer "season_id", null: false
    t.boolean "female", default: false, null: false
    t.string "erst_license_id", null: false
    t.integer "erst_team_id"
    t.integer "erst_club_ids", default: [], null: false, array: true
    t.string "zweit_license_id", null: false
    t.integer "zweit_team_id"
    t.integer "zweit_club_ids", default: [], null: false, array: true
    t.integer "created_by"
    t.integer "assigned_by_game_operation_id"
    t.datetime "dissolved_at"
    t.string "dissolved_reason"
    t.integer "dissolved_by"
    t.boolean "not_counted", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["player_id", "season_id", "female"], name: "index_gf_license_pairs_active", unique: true, where: "(dissolved_at IS NULL)"
    t.index ["player_id", "season_id", "female"], name: "index_gf_license_pairs_on_player_id_and_season_id_and_female"
  end

  create_table "gf_license_requests", force: :cascade do |t|
    t.string "kind", null: false
    t.string "status", default: "pending_consents", null: false
    t.integer "player_id", null: false
    t.integer "season_id", null: false
    t.boolean "female", default: false, null: false
    t.string "license_id"
    t.integer "team_id"
    t.string "existing_license_id"
    t.integer "existing_team_id"
    t.string "requested_role"
    t.bigint "gf_license_pair_id"
    t.integer "requesting_club_id"
    t.integer "requested_by"
    t.datetime "decided_at"
    t.integer "decided_by"
    t.string "decision_reason"
    t.jsonb "data", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["existing_license_id"], name: "index_gf_license_requests_on_existing_license_id"
    t.index ["license_id"], name: "index_gf_license_requests_on_license_id"
    t.index ["player_id", "kind", "season_id", "female"], name: "index_gf_license_requests_one_open", unique: true, where: "((status)::text = ANY ((ARRAY['pending_consents'::character varying, 'ready'::character varying])::text[]))"
    t.index ["player_id", "season_id", "female", "status"], name: "index_gf_license_requests_on_competition"
  end

  create_table "league_groups", force: :cascade do |t|
    t.bigint "game_operation_id", null: false
    t.string "name", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "game_operation_id, lower((name)::text)", name: "index_league_groups_on_go_and_lower_name", unique: true
    t.index ["game_operation_id"], name: "index_league_groups_on_game_operation_id"
  end

  create_table "league_qualifications", force: :cascade do |t|
    t.bigint "source_league_id", null: false
    t.bigint "target_league_id"
    t.integer "rank_from", null: false
    t.integer "rank_to", null: false
    t.string "qualification_type", null: false
    t.string "label"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["source_league_id"], name: "index_league_qualifications_on_source_league_id"
    t.index ["target_league_id"], name: "index_league_qualifications_on_target_league_id"
  end

  create_table "leagues", force: :cascade do |t|
    t.bigint "game_operation_id"
    t.string "name"
    t.string "short_name"
    t.string "season_id"
    t.string "league_class_id"
    t.string "league_category_id"
    t.string "league_system_id"
    t.string "league_type"
    t.boolean "female", default: false
    t.boolean "enable_scorer", default: false
    t.string "field_size"
    t.string "league_modus"
    t.boolean "has_preround", default: false
    t.bigint "league_id_preseason"
    t.bigint "league_id_preround"
    t.string "preround_point_modus"
    t.string "preround_scorer_modus"
    t.string "table_modus"
    t.integer "periods"
    t.integer "period_length"
    t.integer "overtime_length"
    t.string "order_key"
    t.date "deadline"
    t.boolean "before_deadline", default: false
    t.boolean "legacy_league", default: false
    t.bigint "created_by"
    t.bigint "updated_by"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "direct_comparison", default: false, null: false
    t.string "required_documents", default: [], array: true
    t.string "age_group"
    t.bigint "league_id_direct_encounters"
    t.string "banner_link_url"
    t.boolean "parental_consent_required", default: false, null: false
    t.integer "game_duration_minutes", comment: "Angenommene Spieldauer inkl. Puffer in Minuten für die Hallenbelegungs-/Konfliktprüfung; nil = globaler Default / perioden-basierter Fallback"
    t.boolean "referee_feedback_enabled", default: false, null: false
    t.string "legacy_ref"
    t.jsonb "point_corrections", default: {}, null: false, comment: "Punktekorrekturen je Team ({ team_id => { points: ... } }); ersetzt das globale Setting.point_corrections"
    t.string "league_class_name"
    t.string "league_category_name"
    t.string "stream_playlist"
    t.integer "minimum_age", comment: "Mindestalter in Jahren, tagesgenau am Tag der Lizenzbeantragung geprüft; nil = keine Untergrenze. Unabhängig vom Stichtag (deadline/before_deadline)."
    t.boolean "age_limit_override", default: false, null: false
    t.text "age_limit_override_reason"
    t.integer "female_overage_years", comment: "Overage-Regel: Spielerinnen (gender W) duerfen so viele Jahre aelter sein als der Stichtag \"geboren ab\" erlaubt; nil = keine Ausnahme. Nur bei before_deadline = false."
    t.bigint "league_ids_preround", default: [], null: false, array: true
    t.string "preround_transfer_scope"
    t.string "final_standing_tiebreak", default: "shared", null: false, comment: "Endplatzierung: shared oder compare (#998)"
    t.boolean "license_fee_exempt", default: false, null: false, comment: "Lizenzen dieser Liga kostenfrei (#1005), nur bundesweite Admins"
    t.bigint "league_group_id", comment: "Gruppe in der Navigation (api#1012); nil = ungruppiert"
    t.string "group_label", comment: "Bezeichnung in der Ligagruppe (Navigation); nil = aus dem Namen abgeleitet"
    t.string "continuation_type", comment: "Art der Fortführung (League::CONTINUATION_TYPES); nil = keine Fortführung"
    t.string "division_key"
    t.integer "gf_6_8_league_ids", default: [], null: false, array: true
    t.index ["game_operation_id"], name: "index_leagues_on_game_operation_id"
    t.index ["league_group_id"], name: "index_leagues_on_league_group_id"
    t.index ["legacy_ref"], name: "index_leagues_on_legacy_ref", unique: true, where: "(legacy_ref IS NOT NULL)"
    t.index ["season_id", "division_key"], name: "index_leagues_on_season_id_and_division_key", where: "(division_key IS NOT NULL)"
  end

  create_table "license_documents", force: :cascade do |t|
    t.bigint "player_id", null: false
    t.string "license_id"
    t.string "document_type", null: false
    t.bigint "uploaded_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "season_id"
    t.datetime "archived_at"
    t.string "archived_reason"
    t.bigint "archived_by_id"
    t.index ["archived_by_id"], name: "index_license_documents_on_archived_by_id"
    t.index ["player_id", "archived_at"], name: "index_license_documents_on_player_id_and_archived_at"
    t.index ["player_id", "document_type"], name: "index_license_documents_on_player_id_and_document_type"
    t.index ["player_id", "license_id", "document_type"], name: "idx_license_documents_unique", unique: true, where: "(archived_at IS NULL)"
    t.index ["player_id"], name: "index_license_documents_on_player_id"
    t.index ["uploaded_by_id"], name: "index_license_documents_on_uploaded_by_id"
  end

  create_table "license_fee_calculations", force: :cascade do |t|
    t.integer "user_id"
    t.datetime "started_at", precision: nil
    t.string "filename_json"
    t.string "filename_csv"
    t.string "filename_xls"
    t.integer "current_dataset"
    t.integer "season_id"
    t.float "percent"
    t.datetime "created_at", precision: nil, null: false
    t.datetime "updated_at", precision: nil, null: false
    t.string "filename_other_json"
  end

  create_table "merge_logs", force: :cascade do |t|
    t.string "object_type", null: false
    t.bigint "master_id", null: false
    t.string "master_label"
    t.bigint "merged_id", null: false
    t.string "merged_label"
    t.bigint "performed_by_user_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_at"], name: "index_merge_logs_on_created_at"
    t.index ["object_type"], name: "index_merge_logs_on_object_type"
  end

  create_table "player_change_requests", force: :cascade do |t|
    t.bigint "player_id", null: false
    t.integer "club_id", null: false
    t.integer "requested_by_user_id", null: false
    t.integer "reviewed_by_user_id"
    t.string "correction_type", null: false
    t.string "new_value"
    t.string "status", default: "pending", null: false
    t.text "rejection_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "secondary_player_id"
    t.index ["club_id"], name: "index_player_change_requests_on_club_id"
    t.index ["player_id"], name: "index_player_change_requests_on_player_id"
    t.index ["secondary_player_id"], name: "index_player_change_requests_on_secondary_player_id"
    t.index ["status"], name: "index_player_change_requests_on_status"
  end

  create_table "player_game_stats", force: :cascade do |t|
    t.bigint "player_id", null: false
    t.bigint "team_id", null: false
    t.bigint "league_id", null: false
    t.bigint "club_id", null: false, comment: "teams.club_id -- Spielgemeinschaften bleiben unberuecksichtigt (Vorgabe aus #465)"
    t.string "season_id", comment: "leagues.season_id -- bewusst string wie dort, nie als Range filtern"
    t.integer "game_operation_id"
    t.string "league_class_id"
    t.integer "games", default: 0, null: false
    t.integer "goals", default: 0, null: false
    t.integer "assists", default: 0, null: false
    t.integer "penalty_minutes", default: 0, null: false
    t.datetime "computed_at", null: false
    t.index ["club_id", "season_id"], name: "index_player_game_stats_on_club_id_and_season_id"
    t.index ["game_operation_id", "season_id"], name: "index_player_game_stats_on_game_operation_id_and_season_id"
    t.index ["league_class_id"], name: "index_player_game_stats_on_league_class_id"
    t.index ["player_id", "league_id", "team_id"], name: "index_player_game_stats_unique", unique: true
  end

  create_table "player_stat_profiles", primary_key: "player_id", force: :cascade do |t|
    t.bigint "home_club_id"
    t.integer "home_game_operation_id"
    t.datetime "computed_at", null: false
    t.index ["home_club_id"], name: "index_player_stat_profiles_on_home_club_id"
    t.index ["home_game_operation_id"], name: "index_player_stat_profiles_on_home_game_operation_id"
  end

  create_table "player_suspensions", force: :cascade do |t|
    t.bigint "player_id", null: false
    t.bigint "team_id"
    t.date "valid_from", null: false
    t.date "valid_until"
    t.text "reason"
    t.jsonb "affected_licenses", default: [], null: false
    t.bigint "created_by"
    t.datetime "lifted_at"
    t.bigint "lifted_by"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "scope_kind", null: false
    t.integer "games_total"
    t.integer "games_served", default: 0, null: false
    t.jsonb "served_game_ids", default: [], null: false
    t.string "season_id"
    t.string "age_group"
    t.string "field_size"
    t.string "competition_groups", default: [], null: false, array: true
    t.bigint "league_id"
    t.bigint "game_operation_id"
    t.index ["player_id", "lifted_at"], name: "index_player_suspensions_on_player_id_and_lifted_at"
    t.index ["player_id"], name: "index_player_suspensions_on_player_id"
    t.index ["scope_kind", "lifted_at"], name: "index_player_suspensions_on_scope_kind_and_lifted_at"
    t.index ["valid_until"], name: "index_player_suspensions_on_valid_until"
  end

  create_table "players", force: :cascade do |t|
    t.string "first_name"
    t.string "last_name"
    t.date "birthdate"
    t.string "gender"
    t.string "nation_id"
    t.string "security_id"
    t.jsonb "clubs", default: []
    t.jsonb "licenses", default: []
    t.bigint "created_by"
    t.bigint "updated_by"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "email"
    t.datetime "deactivated_at"
    t.integer "deactivated_by"
    t.integer "merged_into_id"
    t.string "deactivation_reason"
    t.datetime "public_last_name_hidden_at", comment: "Gesetzt = Name wird in der oeffentlichen Ausgabe (Scorer, Aufstellung, Statistik, Overlay) durch einen Platzhalter ersetzt. Der Datensatz selbst behaelt den Namen, damit Dubletten- und Sperrpruefung weiter greifen."
    t.bigint "public_last_name_hidden_by", comment: "Konto, das die Anonymisierung gesetzt hat."
    t.string "public_last_name_hidden_reason", comment: "Interner Vermerk, etwa das Aktenzeichen des Loeschantrags."
    t.index ["deactivated_at"], name: "index_players_on_deactivated_at"
    t.index ["public_last_name_hidden_at"], name: "index_players_on_public_last_name_hidden_at", where: "(public_last_name_hidden_at IS NOT NULL)"
  end

  create_table "proceeding_proposals", force: :cascade do |t|
    t.bigint "game_id", null: false
    t.bigint "state_association_id", null: false
    t.string "status", default: "pending", null: false, comment: "pending | rejected | opened"
    t.bigint "created_by_id", comment: "uploadender Schiri/User; ohne FK, User können gelöscht werden"
    t.bigint "decided_by_id"
    t.datetime "decided_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["game_id"], name: "index_proceeding_proposals_on_game_id", unique: true
    t.index ["state_association_id"], name: "index_proceeding_proposals_on_state_association_id"
    t.index ["status"], name: "index_proceeding_proposals_on_status"
  end

  create_table "public_session_usages", force: :cascade do |t|
    t.date "date", null: false
    t.string "endpoint", null: false, comment: "controller#action, z. B. leagues#schedule"
    t.integer "count", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["date", "endpoint"], name: "index_public_session_usages_unique", unique: true
  end

  create_table "referee_assignments", force: :cascade do |t|
    t.bigint "game_id", null: false
    t.integer "referee1_id"
    t.integer "referee2_id"
    t.string "status", default: "tentative", null: false
    t.datetime "notified_tentative_at"
    t.datetime "published_at"
    t.bigint "created_by"
    t.bigint "updated_by"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "coach_id"
    t.integer "club_id"
    t.datetime "license_lists_notified_at"
    t.datetime "observation_reminder_sent_at"
    t.index ["club_id"], name: "index_referee_assignments_on_club_id"
    t.index ["coach_id"], name: "index_referee_assignments_on_coach_id"
    t.index ["game_id"], name: "index_referee_assignments_on_game_id", unique: true
  end

  create_table "referee_availabilities", force: :cascade do |t|
    t.bigint "referee_id", null: false
    t.date "date", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["referee_id", "date"], name: "index_referee_availabilities_on_referee_id_and_date", unique: true
    t.index ["referee_id"], name: "index_referee_availabilities_on_referee_id"
  end

  create_table "referee_calculations", force: :cascade do |t|
    t.integer "user_id"
    t.datetime "started_at", precision: nil
    t.string "filename_json"
    t.string "filename_csv"
    t.string "filename_xls"
    t.integer "current_dataset"
    t.integer "season_id"
    t.float "percent"
    t.datetime "created_at", precision: nil, null: false
    t.datetime "updated_at", precision: nil, null: false
  end

  create_table "referee_change_requests", force: :cascade do |t|
    t.bigint "referee_id", null: false
    t.string "correction_type", null: false, comment: "vorname, nachname, geburtsdatum oder verein"
    t.string "new_value"
    t.bigint "new_club_id"
    t.string "reason", limit: 200
    t.string "status", default: "pending", null: false
    t.string "decision_note", limit: 200
    t.integer "requested_by_user_id"
    t.integer "reviewed_by_user_id"
    t.datetime "decided_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["referee_id", "correction_type"], name: "index_referee_change_requests_pending_unique", unique: true, where: "((status)::text = 'pending'::text)"
    t.index ["referee_id"], name: "index_referee_change_requests_on_referee_id"
    t.index ["status"], name: "index_referee_change_requests_on_status"
  end

  create_table "referee_club_exclusion_requests", force: :cascade do |t|
    t.bigint "referee_id", null: false
    t.bigint "club_id", null: false
    t.string "kind", null: false, comment: "add = Verein aufnehmen, remove = Verein streichen"
    t.string "reason", limit: 120, null: false
    t.string "status", default: "pending", null: false
    t.string "decision_note", limit: 200
    t.integer "decided_by"
    t.datetime "decided_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["club_id"], name: "index_referee_club_exclusion_requests_on_club_id"
    t.index ["referee_id", "club_id"], name: "index_referee_club_exclusion_requests_pending_unique", unique: true, where: "((status)::text = 'pending'::text)"
    t.index ["referee_id"], name: "index_referee_club_exclusion_requests_on_referee_id"
    t.index ["status"], name: "index_referee_club_exclusion_requests_on_status"
  end

  create_table "referee_club_exclusions", force: :cascade do |t|
    t.bigint "referee_id", null: false
    t.bigint "club_id", null: false
    t.string "reason", limit: 120
    t.integer "created_by"
    t.bigint "request_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["club_id"], name: "index_referee_club_exclusions_on_club_id"
    t.index ["referee_id", "club_id"], name: "index_referee_club_exclusions_on_referee_id_and_club_id", unique: true
    t.index ["referee_id"], name: "index_referee_club_exclusions_on_referee_id"
  end

  create_table "referee_course_billing_exports", force: :cascade do |t|
    t.bigint "state_association_id", comment: "NULL: bundesweite Kurse (FD)"
    t.bigint "created_by_user_id"
    t.date "from_date"
    t.date "to_date"
    t.integer "row_count", default: 0, null: false
    t.integer "total_cents", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_by_user_id"], name: "index_referee_course_billing_exports_on_created_by_user_id"
    t.index ["state_association_id"], name: "index_referee_course_billing_exports_on_state_association_id"
  end

  create_table "referee_course_field_templates", force: :cascade do |t|
    t.bigint "state_association_id"
    t.string "label", null: false
    t.string "field_type", null: false
    t.jsonb "options", default: [], null: false
    t.boolean "required", default: false, null: false
    t.integer "position", default: 0, null: false
    t.string "help_text"
    t.boolean "visible_to_lead", default: true, null: false
    t.boolean "include_in_billing_export", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["state_association_id"], name: "index_referee_course_field_templates_on_state_association_id"
  end

  create_table "referee_course_fields", force: :cascade do |t|
    t.bigint "referee_course_id", null: false
    t.string "label", null: false
    t.string "field_type", null: false
    t.jsonb "options", default: [], null: false
    t.boolean "required", default: false, null: false
    t.integer "position", default: 0, null: false
    t.string "help_text"
    t.boolean "visible_to_lead", default: true, null: false
    t.boolean "include_in_billing_export", default: false, null: false
    t.datetime "archived_at", comment: "Ausgeblendet statt geloescht, damit vorhandene Antworten lesbar bleiben."
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["referee_course_id"], name: "index_referee_course_fields_on_referee_course_id"
  end

  create_table "referee_course_imports", force: :cascade do |t|
    t.bigint "uploaded_by_user_id", null: false
    t.string "filename"
    t.string "status", default: "in_review", null: false
    t.integer "total_rows", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.jsonb "skipped_duplicates", default: [], null: false, comment: "Beim Upload uebersprungene Zeilen, die schon in einem frueheren Import angewendet oder offen sind: [{lizenznummer, vorname, nachname, import_id}]"
    t.index ["uploaded_by_user_id"], name: "index_referee_course_imports_on_uploaded_by_user_id"
  end

  create_table "referee_course_leads", force: :cascade do |t|
    t.bigint "referee_course_id", null: false
    t.bigint "user_id", null: false
    t.boolean "lead", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["referee_course_id", "user_id"], name: "index_referee_course_leads_on_referee_course_id_and_user_id", unique: true
    t.index ["referee_course_id"], name: "index_referee_course_leads_on_referee_course_id"
    t.index ["user_id"], name: "index_referee_course_leads_on_user_id"
  end

  create_table "referee_course_registrations", force: :cascade do |t|
    t.bigint "referee_course_id", null: false
    t.bigint "referee_id"
    t.bigint "user_id"
    t.string "vorname", null: false
    t.string "nachname", null: false
    t.date "geburtsdatum", null: false
    t.string "email"
    t.string "telefon"
    t.bigint "club_id", comment: "NULL: kein Verein"
    t.bigint "billing_club_id", comment: "Kostenuebernehmender Verein, Vorgabe = club_id"
    t.text "billing_address", comment: "Nur ohne Verein"
    t.text "remarks"
    t.bigint "desired_license_level_id"
    t.bigint "awarded_license_level_id"
    t.string "stated_lizenznummer"
    t.string "guardian_name"
    t.string "guardian_email"
    t.datetime "guardian_confirmed_at"
    t.string "status", default: "registered", null: false
    t.datetime "cancelled_at"
    t.string "result"
    t.string "test_version"
    t.decimal "points", precision: 6, scale: 2
    t.string "identity_match", default: "new_person", null: false
    t.jsonb "match_candidates", default: [], null: false
    t.jsonb "custom_answers", default: {}, null: false
    t.string "email_confirmation_token_digest"
    t.string "cancel_token_digest"
    t.string "consent_version"
    t.datetime "consent_at"
    t.string "consent_ip"
    t.datetime "billed_at"
    t.bigint "billing_export_id"
    t.bigint "registered_by_user_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "guardian_token_digest"
    t.datetime "guardian_token_expires_at"
    t.string "source", default: "admin", null: false, comment: "admin, portal, club, public"
    t.datetime "email_confirmation_expires_at"
    t.datetime "email_confirmed_at"
    t.boolean "held_seat_at_cancel", default: false, null: false
    t.datetime "club_confirmed_at"
    t.bigint "club_confirmed_by_user_id"
    t.text "club_decline_reason"
    t.string "referee_claim_token_digest"
    t.datetime "referee_claim_expires_at"
    t.bigint "referee_claim_referee_id"
    t.datetime "referee_claimed_at"
    t.index "referee_course_id, lower((email)::text), geburtsdatum, lower((vorname)::text)", name: "idx_course_registrations_unique_person", unique: true, where: "((email IS NOT NULL) AND ((status)::text <> ALL ((ARRAY['cancelled_by_participant'::character varying, 'cancelled_by_organizer'::character varying, 'pending_email'::character varying, 'declined_by_club'::character varying])::text[])))"
    t.index ["awarded_license_level_id"], name: "index_referee_course_registrations_on_awarded_license_level_id"
    t.index ["billing_club_id"], name: "index_referee_course_registrations_on_billing_club_id"
    t.index ["billing_export_id"], name: "index_referee_course_registrations_on_billing_export_id"
    t.index ["cancel_token_digest"], name: "index_referee_course_registrations_on_cancel_token_digest", unique: true
    t.index ["club_confirmed_by_user_id"], name: "idx_on_club_confirmed_by_user_id_fc5da1b134"
    t.index ["club_id"], name: "index_referee_course_registrations_on_club_id"
    t.index ["desired_license_level_id"], name: "index_referee_course_registrations_on_desired_license_level_id"
    t.index ["email_confirmation_token_digest"], name: "idx_on_email_confirmation_token_digest_ab16d1dcc9", unique: true
    t.index ["guardian_token_digest"], name: "index_referee_course_registrations_on_guardian_token_digest", unique: true
    t.index ["referee_course_id", "referee_id"], name: "idx_course_registrations_unique_referee", unique: true, where: "((referee_id IS NOT NULL) AND ((status)::text <> ALL ((ARRAY['cancelled_by_participant'::character varying, 'cancelled_by_organizer'::character varying, 'pending_email'::character varying, 'declined_by_club'::character varying])::text[])))"
    t.index ["referee_claim_token_digest"], name: "index_course_registrations_on_referee_claim_digest", unique: true
    t.index ["referee_course_id"], name: "index_referee_course_registrations_on_referee_course_id"
    t.index ["referee_id"], name: "index_referee_course_registrations_on_referee_id"
    t.index ["registered_by_user_id"], name: "index_referee_course_registrations_on_registered_by_user_id"
    t.index ["user_id"], name: "index_referee_course_registrations_on_user_id"
  end

  create_table "referee_course_results", force: :cascade do |t|
    t.bigint "referee_course_import_id"
    t.bigint "referee_id"
    t.bigint "state_association_id"
    t.integer "csv_lizenznummer"
    t.string "csv_vorname"
    t.string "csv_nachname"
    t.date "csv_geburtsdatum"
    t.string "csv_verein"
    t.string "csv_email"
    t.integer "master_lizenznummer_by_importer"
    t.string "master_vorname_by_importer"
    t.string "master_nachname_by_importer"
    t.date "master_geburtsdatum_by_importer"
    t.integer "master_club_id_by_importer"
    t.string "master_email_by_importer"
    t.integer "master_lizenznummer_final"
    t.string "master_vorname_final"
    t.string "master_nachname_final"
    t.date "master_geburtsdatum_final"
    t.integer "master_club_id_final"
    t.string "master_email_final"
    t.string "lizenzstufe"
    t.date "gueltigkeit"
    t.date "kursstichtag"
    t.jsonb "course_data", default: {}, null: false
    t.jsonb "import_warnings", default: [], null: false
    t.string "match_type", null: false
    t.integer "match_field_count", default: 0, null: false
    t.boolean "new_referee_created", default: false, null: false
    t.string "status", default: "pending_review", null: false
    t.bigint "reviewed_by_user_id"
    t.datetime "reviewed_at"
    t.datetime "applied_at"
    t.text "rejection_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "license_notification_pending", default: false, null: false
    t.boolean "deferred", default: false, null: false
    t.datetime "submitted_at"
    t.bigint "referee_course_id"
    t.bigint "referee_course_registration_id"
    t.index ["referee_course_id"], name: "index_referee_course_results_on_referee_course_id"
    t.index ["referee_course_import_id"], name: "index_referee_course_results_on_referee_course_import_id"
    t.index ["referee_course_registration_id"], name: "index_referee_course_results_on_referee_course_registration_id", unique: true, where: "(referee_course_registration_id IS NOT NULL)"
    t.index ["referee_id"], name: "index_referee_course_results_on_referee_id"
    t.index ["reviewed_by_user_id"], name: "index_referee_course_results_on_reviewed_by_user_id"
    t.index ["state_association_id", "status"], name: "index_referee_course_results_on_state_association_id_and_status"
    t.index ["state_association_id"], name: "index_referee_course_results_on_state_association_id"
    t.index ["status"], name: "index_referee_course_results_on_status"
    t.index ["submitted_at"], name: "index_referee_course_results_on_submitted_at"
  end

  create_table "referee_courses", force: :cascade do |t|
    t.string "title", null: false
    t.string "course_type", null: false
    t.integer "license_level_ids", default: [], null: false, comment: "Erlaubte Ziel-Lizenzstufen (referee_license_levels). Leer: keine Lizenz.", array: true
    t.bigint "state_association_id", comment: "Verantwortlicher LV. NULL: bundesweiter Kurs (FD)."
    t.integer "partner_state_association_ids", default: [], null: false, comment: "Weitere LV, die den Kurs mitverwalten.", array: true
    t.bigint "hosting_club_id"
    t.bigint "prerequisite_course_id"
    t.text "prerequisites_note"
    t.string "format", default: "in_person", null: false
    t.jsonb "sessions", default: [], null: false, comment: "[{starts_at, ends_at, format, location, online_url}]"
    t.date "starts_on"
    t.date "ends_on"
    t.string "online_platform"
    t.string "registration_mode", default: "open", null: false
    t.integer "min_participants"
    t.integer "max_participants"
    t.datetime "registration_opens_at"
    t.datetime "registration_deadline"
    t.datetime "cancellation_deadline"
    t.integer "min_age"
    t.integer "fee_member_cents"
    t.integer "fee_non_member_cents"
    t.boolean "fee_only_on_license", default: false, null: false
    t.boolean "no_show_billable", default: false, null: false
    t.boolean "bill_state_association", default: false, null: false
    t.string "fee_note"
    t.boolean "public", default: true, null: false
    t.string "status", default: "draft", null: false
    t.string "contact_email"
    t.text "description"
    t.bigint "created_by_user_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_by_user_id"], name: "index_referee_courses_on_created_by_user_id"
    t.index ["hosting_club_id"], name: "index_referee_courses_on_hosting_club_id"
    t.index ["prerequisite_course_id"], name: "index_referee_courses_on_prerequisite_course_id"
    t.index ["starts_on"], name: "index_referee_courses_on_starts_on"
    t.index ["state_association_id"], name: "index_referee_courses_on_state_association_id"
    t.index ["status"], name: "index_referee_courses_on_status"
  end

  create_table "referee_feedback_dismissals", force: :cascade do |t|
    t.bigint "game_id", null: false
    t.bigint "team_id", null: false
    t.bigint "dismissed_by_user_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["game_id", "team_id"], name: "index_referee_feedback_dismissals_on_game_id_and_team_id", unique: true
    t.index ["team_id"], name: "index_referee_feedback_dismissals_on_team_id"
  end

  create_table "referee_feedback_invitations", force: :cascade do |t|
    t.bigint "game_id", null: false
    t.bigint "team_id", null: false
    t.bigint "player_id"
    t.string "email", null: false
    t.string "token_digest", null: false
    t.datetime "expires_at", null: false
    t.datetime "used_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["game_id", "team_id"], name: "index_referee_feedback_invitations_on_game_id_and_team_id", unique: true
    t.index ["token_digest"], name: "index_referee_feedback_invitations_on_token_digest", unique: true
  end

  create_table "referee_feedbacks", force: :cascade do |t|
    t.bigint "game_id", null: false
    t.bigint "team_id", null: false
    t.bigint "club_id"
    t.bigint "submitted_by_user_id"
    t.bigint "referee1_id"
    t.bigint "referee2_id"
    t.string "referee_names"
    t.integer "line_rating", null: false
    t.text "line_comment"
    t.integer "communication_rating", null: false
    t.text "communication_comment"
    t.text "general_comment"
    t.string "status", default: "visible", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "submitted_by_player_id"
    t.string "submitted_by_email"
    t.index ["game_id", "team_id"], name: "index_referee_feedbacks_on_game_id_and_team_id", unique: true
    t.index ["game_id"], name: "index_referee_feedbacks_on_game_id"
    t.index ["referee1_id"], name: "index_referee_feedbacks_on_referee1_id"
    t.index ["referee2_id"], name: "index_referee_feedbacks_on_referee2_id"
    t.index ["team_id"], name: "index_referee_feedbacks_on_team_id"
  end

  create_table "referee_license_levels", force: :cascade do |t|
    t.string "name", null: false
    t.boolean "active", default: true, null: false
    t.integer "position"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "validity_years", default: 1, null: false
    t.index ["name"], name: "index_referee_license_levels_on_name", unique: true
  end

  create_table "referee_license_suggestion_rules", force: :cascade do |t|
    t.string "course_type", null: false
    t.bigint "referee_license_level_id", null: false
    t.integer "min_games", comment: "NULL: ohne Bedingung"
    t.string "field_size", default: "all", null: false, comment: "all | KF | GF"
    t.string "age_groups", default: [], null: false, comment: "Gezählte Altersklassen (leagues.age_group). Nur bei min_games, dann nicht leer.", array: true
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["course_type"], name: "index_referee_license_suggestion_rules_on_course_type"
    t.index ["referee_license_level_id"], name: "idx_on_referee_license_level_id_d8da0f8cb3"
  end

  create_table "referee_observation_ratings", force: :cascade do |t|
    t.bigint "referee_observation_id", null: false
    t.bigint "referee_id", null: false
    t.string "referee_name"
    t.integer "position", null: false
    t.integer "stick_play_rating"
    t.integer "physical_play_rating"
    t.integer "penalty_line_rating"
    t.integer "game_management_rating"
    t.integer "overall_rating"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["referee_id"], name: "index_referee_observation_ratings_on_referee_id"
    t.index ["referee_observation_id", "referee_id"], name: "index_ror_on_observation_and_referee", unique: true
    t.index ["referee_observation_id"], name: "index_ror_on_observation"
  end

  create_table "referee_observations", force: :cascade do |t|
    t.bigint "game_id", null: false
    t.bigint "coach_id", null: false
    t.bigint "referee_assignment_id"
    t.bigint "game_operation_id", null: false
    t.bigint "created_by_user_id", null: false
    t.string "coach_name"
    t.text "match_description"
    t.text "stick_play_comment"
    t.text "physical_play_comment"
    t.text "penalty_line_comment"
    t.text "game_management_comment"
    t.text "other_matters"
    t.text "final_comments"
    t.integer "pair_stick_play_rating"
    t.integer "pair_physical_play_rating"
    t.integer "pair_penalty_line_rating"
    t.integer "pair_game_management_rating"
    t.integer "pair_overall_rating"
    t.string "status", default: "visible", null: false
    t.datetime "submitted_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "edited_at"
    t.index ["coach_id"], name: "index_referee_observations_on_coach_id"
    t.index ["game_id", "coach_id"], name: "index_referee_observations_on_game_id_and_coach_id", unique: true
    t.index ["game_id"], name: "index_referee_observations_on_game_id"
    t.index ["game_operation_id"], name: "index_referee_observations_on_game_operation_id"
  end

  create_table "referee_qualification_types", force: :cascade do |t|
    t.string "name", null: false
    t.string "short_name"
    t.boolean "active", default: true, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["name"], name: "index_referee_qualification_types_on_name", unique: true
  end

  create_table "referee_qualifications", force: :cascade do |t|
    t.bigint "referee_id", null: false
    t.bigint "referee_qualification_type_id", null: false
    t.date "valid_until"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["referee_id", "referee_qualification_type_id"], name: "index_referee_qualifications_on_referee_and_type", unique: true
    t.index ["referee_id"], name: "index_referee_qualifications_on_referee_id"
    t.index ["referee_qualification_type_id"], name: "index_referee_qualifications_on_referee_qualification_type_id"
  end

  create_table "referee_taggings", force: :cascade do |t|
    t.bigint "referee_id", null: false
    t.bigint "referee_tag_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["referee_id", "referee_tag_id"], name: "index_referee_taggings_on_referee_id_and_referee_tag_id", unique: true
    t.index ["referee_tag_id"], name: "index_referee_taggings_on_referee_tag_id"
  end

  create_table "referee_tags", force: :cascade do |t|
    t.string "name", null: false
    t.string "color"
    t.bigint "game_operation_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["game_operation_id", "name"], name: "index_referee_tags_on_game_operation_id_and_name", unique: true
  end

  create_table "referees", force: :cascade do |t|
    t.integer "lizenznummer"
    t.string "vorname", null: false
    t.string "nachname", null: false
    t.date "geburtsdatum"
    t.string "email"
    t.integer "game_operation_id"
    t.string "lizenzstufe"
    t.date "gueltigkeit"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "strasse"
    t.string "hausnummer"
    t.string "plz"
    t.string "ort"
    t.integer "partner_lizenznummer"
    t.boolean "guest", default: false, null: false
    t.integer "club_id"
    t.integer "merged_into_id"
    t.string "telefonnummer"
    t.boolean "kurzfristig_mobil", default: false, null: false
    t.boolean "share_contact_with_officials", comment: "Einwilligung: Telefonnummer und E-Mail sind fuer die am selben Spiel angesetzten Schiris und den Coach sichtbar. NULL = noch nicht gefragt."
    t.datetime "share_contact_decided_at", comment: "Zeitpunkt der letzten Entscheidung zu share_contact_with_officials (Zustimmung oder Widerruf). NULL = noch nicht entschieden."
    t.index ["club_id"], name: "index_referees_on_club_id"
    t.index ["game_operation_id"], name: "index_referees_on_game_operation_id"
    t.index ["lizenznummer"], name: "index_referees_on_lizenznummer", unique: true, where: "(lizenznummer IS NOT NULL)"
  end

  create_table "round_eligibility_grants", force: :cascade do |t|
    t.bigint "league_id", null: false
    t.bigint "player_id", null: false
    t.string "reason", null: false
    t.integer "created_by"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["league_id", "player_id"], name: "index_round_eligibility_grants_on_league_id_and_player_id", unique: true
    t.index ["player_id"], name: "index_round_eligibility_grants_on_player_id"
  end

  create_table "settings", force: :cascade do |t|
    t.jsonb "nations", default: {}
    t.jsonb "league_categories", default: {}
    t.jsonb "league_classes", default: {}
    t.jsonb "league_systems", default: {}
    t.jsonb "seasons", default: {}
    t.jsonb "systems", default: {}
    t.jsonb "user_groups", default: {}
    t.jsonb "penalties", default: {}
    t.jsonb "penalty_codes", default: {}
    t.jsonb "point_corrections", default: {}
    t.jsonb "liveticker", default: {}
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.jsonb "stream_templates", default: {}
    t.jsonb "referee_course_processes", default: {}, null: false, comment: "Schalter fuer die Kursprozesse: CSV-Import der Kursergebnisse und Kurse im System. Leer heisst Vorgabe (Import an, Kurse aus), siehe Setting.referee_course_processes."
    t.jsonb "deadlines", default: {}, null: false, comment: "Abweichende Fristen (api#1062); fehlender Schlüssel = Vorgabe"
    t.boolean "gf_role_mails_enabled", default: false, null: false
    t.boolean "gf_license_requests_enabled", default: false, null: false
    t.integer "gf_quota_limit", default: 6
    t.integer "gf_quota_top_limit", default: 2
    t.string "gf_quota_top_classes", default: ["1fbl", "2fbl"], null: false, array: true
    t.boolean "gf_quota_u19_not_counted", default: true, null: false
    t.boolean "gf_quota_u19_second_allowed", default: true, null: false
    t.string "age_classes_from_season", comment: "Ab dieser Saison übernehmen Ligen die Grenzen der Altersklasse (#1064); leer = noch nicht"
  end

  create_table "state_association_checklist_items", force: :cascade do |t|
    t.bigint "state_association_id", null: false
    t.text "question", null: false
    t.integer "position", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["state_association_id"], name: "index_state_association_checklist_items_on_state_association_id"
  end

  create_table "state_association_releases", force: :cascade do |t|
    t.bigint "grantor_state_association_id", null: false
    t.bigint "recipient_game_operation_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "season_id", null: false
    t.index ["grantor_state_association_id", "recipient_game_operation_id", "season_id"], name: "index_sa_releases_on_grantor_recipient_season", unique: true
    t.index ["grantor_state_association_id"], name: "index_sa_releases_on_grantor_id"
    t.index ["recipient_game_operation_id"], name: "index_sa_releases_on_recipient_go_id"
    t.index ["season_id"], name: "index_sa_releases_on_season_id"
  end

  create_table "state_associations", force: :cascade do |t|
    t.string "name", null: false
    t.string "short_name"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "vsk_email"
    t.string "sbk_email"
    t.integer "parent_id"
    t.boolean "express_license_enabled", default: false
    t.boolean "require_paper_game_report", default: false
    t.boolean "scan_required", default: false, null: false
    t.string "banner_link_url"
    t.boolean "referee_license_review_enabled", default: false, null: false
    t.boolean "manual_proceeding_creation", default: false, null: false, comment: "Wenn true: keine automatische VSK-Mail, stattdessen Verfahrensvorschlag an die SBK"
    t.boolean "referee_assignment_enabled", default: false, null: false
    t.boolean "report_form_email_enabled", default: false, null: false, comment: "Wenn true: Berichtsformular des Schiris wird per E-Mail an die VSK versendet"
    t.string "rsk_email", comment: "Postfach für Schiedsrichteransetzungen über den Saisonmanager"
    t.boolean "referee_assignment_external_enabled", default: false, null: false
    t.boolean "person_level_assignment_default", default: false, null: false
    t.string "states", default: [], null: false, comment: "Bundeslaender im Zustaendigkeitsbereich (ISO-Kuerzel, z. B. de-nw)", array: true
    t.boolean "requested_license_playable", default: false, null: false, comment: "Wenn true: Spieler mit Lizenzstatus „beantragt“ duerfen im Spielbetrieb dieses Verbands aufgestellt werden"
    t.boolean "team_info_editable_during_season", default: true, null: false, comment: "Wenn true: Vereine duerfen Name, Kuerzel und Logo ihrer Mannschaften auch nach dem ersten Spieltag aendern"
    t.boolean "coach_assignment_enabled", default: false, null: false, comment: "Reduzierter Ansetzungsmodus: die RSK setzt zusätzlich Schiedsrichtercoaches an. Wirkt nur bei Hauptschalter an und Personenebene aus."
    t.boolean "course_club_confirmation_required", default: false, null: false, comment: "Schiri-Kurse: Selbstanmeldungen (Portal, oeffentlich) mit Verein als Zahler muss der Verein bestaetigen, bevor sie einen Platz bekommen."
    t.string "license_deadline"
    t.string "license_request_cutoff"
    t.string "express_request_cutoff"
    t.integer "gf_quota_limit"
    t.integer "gf_quota_top_limit"
    t.string "gf_quota_top_classes", default: [], null: false, array: true
    t.boolean "gf_quota_u19_not_counted", default: true, null: false
    t.boolean "gf_quota_u19_second_allowed", default: true, null: false
    t.string "second_license_deadline"
    t.string "second_license_email"
    t.string "second_license_men_max_class"
    t.boolean "gf_swap_within_club_only", default: false, null: false
    t.index ["parent_id"], name: "index_state_associations_on_parent_id"
  end

  create_table "stream_broadcasts", force: :cascade do |t|
    t.string "broadcast_id", null: false
    t.string "stream_id"
    t.bigint "game_id"
    t.string "title"
    t.datetime "last_active_at"
    t.datetime "signal_lost_at"
    t.datetime "ended_at"
    t.string "ended_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "promote_to_public", default: false, null: false
    t.datetime "promoted_at"
    t.datetime "actual_start_at", comment: "liveStreamingDetails.actualStartTime: Sekunde 0 der Aufzeichnung"
    t.integer "vod_duration_seconds", comment: "contentDetails.duration der Aufzeichnung in Sekunden (nicht actualEndTime)"
    t.string "chapters_digest", comment: "SHA256 des zuletzt geschriebenen Markenblocks; gleich heißt: nichts zu schreiben"
    t.datetime "chapters_written_at"
    t.datetime "chapters_checked_at", comment: "Letzte Nachrechnung nach Ablauf der Erstschreibfrist (einmal täglich)"
    t.integer "chapters_attempts", default: 0, null: false, comment: "Fehlversuche für chapters_attempt_digest"
    t.string "chapters_attempt_digest"
    t.datetime "chapters_failed_at", comment: "Endgültig gescheitert für chapters_attempt_digest; ein neuer Inhalt versucht es erneut"
    t.integer "offset_seconds", comment: "Versatz Bild zu Hallenzeit in s (positiv: Bild liegt dahinter); NULL = nicht kalibriert"
    t.datetime "calibrated_at"
    t.bigint "calibrated_by_user_id", comment: "NULL bei Kalibrierung über den Mail-Link"
    t.string "calibrated_via", comment: "link / user"
    t.datetime "highlight_fallback_at", comment: "Ersatzweg Highlight-Link an das Tablet-Konto geprüft; NULL = noch nicht"
    t.datetime "overdue_reported_at", comment: "Offene Zusage einmal gemeldet (StreamWatchdog#melde_offene_zusagen)"
    t.datetime "highlight_escalated_at", comment: "Highlight-Link an den Bundesligarat eskaliert; NULL = noch nicht"
    t.index ["broadcast_id"], name: "index_stream_broadcasts_on_broadcast_id", unique: true
    t.index ["ended_at"], name: "index_stream_broadcasts_on_ended_at"
    t.index ["game_id"], name: "index_stream_broadcasts_on_game_id"
    t.index ["promote_to_public", "promoted_at"], name: "index_stream_broadcasts_auf_faellige_veroeffentlichung", where: "(promote_to_public AND (promoted_at IS NULL))"
  end

  create_table "stream_credentials", force: :cascade do |t|
    t.text "refresh_token_ciphertext"
    t.string "client_id"
    t.string "channel_id"
    t.string "channel_title"
    t.string "scope"
    t.datetime "connected_at"
    t.integer "connected_by_user_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "singleton", default: 0, null: false
    t.index ["singleton"], name: "index_stream_credentials_on_singleton", unique: true
  end

  create_table "tablet_highlight_requests", force: :cascade do |t|
    t.bigint "game_id", null: false
    t.bigint "user_id", comment: "Angemeldet: Mail an die Kontoadresse, keine Adresse gespeichert"
    t.string "email", comment: "Eingegebene Adresse, nach dem Versand gelöscht"
    t.string "token_nonce", comment: "Zufallsanteil des Links; der Link selbst entsteht per HMAC erst beim Versand"
    t.string "token_digest", comment: "SHA256 des Links, erst beim Versand erzeugt"
    t.integer "send_attempts", default: 0, null: false, comment: "Fehlgeschlagene Versandversuche"
    t.datetime "sent_at"
    t.datetime "expires_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "fallback", default: false, null: false, comment: "Ersatzweg: nicht angefordert, ging an das Konto, das am Tablet erfasst hat"
    t.boolean "escalation", default: false, null: false, comment: "Eskalation: nach 24 h nicht kalibriert, ging an den Bundesligarat"
    t.index ["game_id"], name: "index_tablet_highlight_requests_on_game_id"
    t.index ["sent_at"], name: "index_tablet_highlight_requests_on_sent_at"
    t.index ["token_digest"], name: "index_tablet_highlight_requests_on_token_digest", unique: true
  end

  create_table "teams", force: :cascade do |t|
    t.bigint "club_id"
    t.bigint "league_id"
    t.string "name"
    t.string "short_name"
    t.boolean "approved", default: false
    t.boolean "syndicate", default: false
    t.integer "syndicate_clubs", default: [], array: true
    t.integer "cup_leagues", default: [], array: true
    t.string "contact_person"
    t.string "contact_email"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "legacy_ref"
    t.string "feedback_contact_email"
    t.boolean "feedback_contact_prefer_captain", default: false, null: false
    t.datetime "feedback_contact_updated_at"
    t.bigint "feedback_contact_updated_by"
    t.string "stream_key"
    t.bigint "preround_team_id", comment: "Vorrundenteam dieser Mannschaft (eigene Fortführungs-Mannschaft); nil = keine Zuordnung"
    t.index ["club_id"], name: "index_teams_on_club_id"
    t.index ["legacy_ref"], name: "index_teams_on_legacy_ref", unique: true, where: "(legacy_ref IS NOT NULL)"
    t.index ["preround_team_id"], name: "index_teams_on_preround_team_id", where: "(preround_team_id IS NOT NULL)"
    t.index ["stream_key"], name: "index_teams_on_stream_key", where: "(stream_key IS NOT NULL)"
  end

  create_table "transfer_requests", force: :cascade do |t|
    t.bigint "player_id", null: false
    t.bigint "requesting_club_id", null: false
    t.bigint "former_club_id", null: false
    t.string "status", default: "pending_club", null: false
    t.integer "created_by", null: false
    t.integer "approved_by_club_user_id"
    t.datetime "club_approved_at"
    t.integer "approved_by_lv_user_id"
    t.datetime "lv_approved_at"
    t.integer "rejected_by"
    t.datetime "rejected_at"
    t.text "rejection_reason"
    t.integer "season_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.date "effective_date"
    t.string "request_type", default: "transfer", null: false
    t.integer "revoked_by"
    t.datetime "revoked_at"
    t.text "revocation_reason"
    t.string "player_confirmation_token"
    t.datetime "player_approved_at"
    t.datetime "player_rejected_at"
    t.boolean "direct", default: false, null: false
    t.integer "withdrawn_by"
    t.datetime "withdrawn_at"
    t.datetime "player_confirmation_resent_at"
    t.integer "player_confirmation_resent_by"
    t.string "player_confirmation_token_digest"
    t.index ["former_club_id"], name: "index_transfer_requests_on_former_club_id"
    t.index ["player_confirmation_token"], name: "index_transfer_requests_on_player_confirmation_token", unique: true
    t.index ["player_confirmation_token_digest"], name: "index_transfer_requests_on_player_confirmation_token_digest", unique: true
    t.index ["player_id", "requesting_club_id"], name: "index_transfer_requests_on_player_id_active_release", unique: true, where: "(((status)::text = ANY (ARRAY[('pending_club'::character varying)::text, ('pending_player'::character varying)::text, ('pending_lv'::character varying)::text, ('scheduled'::character varying)::text])) AND ((request_type)::text = 'release'::text))"
    t.index ["player_id"], name: "index_transfer_requests_on_player_id"
    t.index ["player_id"], name: "index_transfer_requests_on_player_id_active_transfer", unique: true, where: "(((status)::text = ANY (ARRAY[('pending_club'::character varying)::text, ('pending_player'::character varying)::text, ('pending_lv'::character varying)::text, ('scheduled'::character varying)::text])) AND ((request_type)::text = 'transfer'::text))"
    t.index ["request_type"], name: "index_transfer_requests_on_request_type"
    t.index ["requesting_club_id"], name: "index_transfer_requests_on_requesting_club_id"
    t.index ["status"], name: "index_transfer_requests_on_status"
  end

  create_table "transfers", force: :cascade do |t|
    t.bigint "player_id"
    t.bigint "former_club_id"
    t.bigint "new_club_id"
    t.string "season_id"
    t.bigint "created_by"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
  end

  create_table "users", force: :cascade do |t|
    t.string "user_name", null: false
    t.string "email"
    t.string "first_name"
    t.string "last_name"
    t.string "password_digest"
    t.bigint "club_id"
    t.integer "teams", default: [], array: true
    t.jsonb "permissions", default: []
    t.string "password_reset_token_digest"
    t.datetime "password_reset_expires_at"
    t.datetime "last_login_at"
    t.string "hash_id"
    t.string "description"
    t.boolean "privacy_approved", default: false
    t.bigint "created_by"
    t.bigint "updated_by"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "referee_id"
    t.string "language", default: "de", null: false
    t.boolean "receive_info_mails", default: true, null: false
    t.datetime "archived_at"
    t.bigint "archived_by"
    t.string "pending_email"
    t.string "email_confirmation_token_digest"
    t.datetime "email_confirmation_expires_at"
    t.datetime "password_reset_sent_at"
    t.index ["email_confirmation_token_digest"], name: "index_users_on_email_confirmation_token_digest", where: "(email_confirmation_token_digest IS NOT NULL)"
    t.index ["password_reset_token_digest"], name: "index_users_on_password_reset_token_digest", unique: true
    t.index ["referee_id"], name: "index_users_on_referee_id"
    t.index ["referee_id"], name: "index_users_on_referee_id_unique", unique: true, where: "(referee_id IS NOT NULL)"
    t.index ["user_name"], name: "index_users_on_user_name", unique: true
  end

  create_table "versions", force: :cascade do |t|
    t.string "item_type", null: false
    t.bigint "item_id", null: false
    t.string "event", null: false
    t.string "whodunnit"
    t.text "object"
    t.datetime "created_at"
    t.index ["item_type", "item_id"], name: "index_versions_on_item_type_and_item_id"
  end

  add_foreign_key "active_storage_attachments", "active_storage_blobs", column: "blob_id"
  add_foreign_key "active_storage_variant_records", "active_storage_blobs", column: "blob_id"
  add_foreign_key "api_key_applications", "api_keys"
  add_foreign_key "api_key_usages", "api_keys"
  add_foreign_key "document_types", "game_operations"
  add_foreign_key "feedback_theme_taggings", "feedback_themes"
  add_foreign_key "feedback_theme_taggings", "referee_feedbacks"
  add_foreign_key "game_day_overlay_links", "game_days"
  add_foreign_key "game_day_overlay_links", "users", column: "created_by_id"
  add_foreign_key "game_day_overlay_read_links", "clubs"
  add_foreign_key "game_day_overlay_read_links", "game_days"
  add_foreign_key "game_day_overlay_read_links", "users", column: "created_by_id"
  add_foreign_key "game_day_referee_confirmations", "game_days"
  add_foreign_key "game_day_referee_confirmations", "referees"
  add_foreign_key "game_day_secretary_link_game_days", "game_day_secretary_links"
  add_foreign_key "game_day_secretary_link_game_days", "game_days"
  add_foreign_key "game_day_secretary_links", "users", column: "created_by_id"
  add_foreign_key "game_day_team_confirmations", "game_days"
  add_foreign_key "game_day_team_confirmations", "teams"
  add_foreign_key "game_days", "arenas"
  add_foreign_key "game_days", "clubs"
  add_foreign_key "game_days", "leagues"
  add_foreign_key "game_protests", "games"
  add_foreign_key "game_referee_reports", "games"
  add_foreign_key "game_referee_reports", "users", column: "uploaded_by_id"
  add_foreign_key "game_scans", "games"
  add_foreign_key "game_scans", "users", column: "uploaded_by_id"
  add_foreign_key "game_shots", "games", on_delete: :cascade
  add_foreign_key "games", "game_days"
  add_foreign_key "gf_license_consents", "gf_license_requests"
  add_foreign_key "gf_license_pair_events", "gf_license_pairs"
  add_foreign_key "league_groups", "game_operations"
  add_foreign_key "league_qualifications", "leagues", column: "source_league_id"
  add_foreign_key "league_qualifications", "leagues", column: "target_league_id"
  add_foreign_key "leagues", "game_operations"
  add_foreign_key "leagues", "league_groups", on_delete: :nullify
  add_foreign_key "license_documents", "players"
  add_foreign_key "license_documents", "users", column: "archived_by_id"
  add_foreign_key "license_documents", "users", column: "uploaded_by_id"
  add_foreign_key "player_change_requests", "players"
  add_foreign_key "player_change_requests", "players", column: "secondary_player_id"
  add_foreign_key "player_game_stats", "players"
  add_foreign_key "players", "players", column: "merged_into_id"
  add_foreign_key "referee_assignments", "games"
  add_foreign_key "referee_assignments", "referees", column: "referee1_id"
  add_foreign_key "referee_assignments", "referees", column: "referee2_id"
  add_foreign_key "referee_availabilities", "referees"
  add_foreign_key "referee_change_requests", "clubs", column: "new_club_id"
  add_foreign_key "referee_change_requests", "referees"
  add_foreign_key "referee_club_exclusion_requests", "clubs"
  add_foreign_key "referee_club_exclusion_requests", "referees"
  add_foreign_key "referee_club_exclusions", "clubs"
  add_foreign_key "referee_club_exclusions", "referees"
  add_foreign_key "referee_course_billing_exports", "state_associations"
  add_foreign_key "referee_course_billing_exports", "users", column: "created_by_user_id"
  add_foreign_key "referee_course_field_templates", "state_associations"
  add_foreign_key "referee_course_fields", "referee_courses"
  add_foreign_key "referee_course_imports", "users", column: "uploaded_by_user_id"
  add_foreign_key "referee_course_leads", "referee_courses"
  add_foreign_key "referee_course_leads", "users"
  add_foreign_key "referee_course_registrations", "clubs"
  add_foreign_key "referee_course_registrations", "clubs", column: "billing_club_id"
  add_foreign_key "referee_course_registrations", "referee_course_billing_exports", column: "billing_export_id"
  add_foreign_key "referee_course_registrations", "referee_courses"
  add_foreign_key "referee_course_registrations", "referee_license_levels", column: "awarded_license_level_id"
  add_foreign_key "referee_course_registrations", "referee_license_levels", column: "desired_license_level_id"
  add_foreign_key "referee_course_registrations", "referees"
  add_foreign_key "referee_course_registrations", "users"
  add_foreign_key "referee_course_registrations", "users", column: "club_confirmed_by_user_id"
  add_foreign_key "referee_course_registrations", "users", column: "registered_by_user_id"
  add_foreign_key "referee_course_results", "referee_course_imports"
  add_foreign_key "referee_course_results", "referee_course_registrations"
  add_foreign_key "referee_course_results", "referee_courses"
  add_foreign_key "referee_course_results", "referees"
  add_foreign_key "referee_course_results", "state_associations"
  add_foreign_key "referee_course_results", "users", column: "reviewed_by_user_id"
  add_foreign_key "referee_courses", "clubs", column: "hosting_club_id"
  add_foreign_key "referee_courses", "referee_courses", column: "prerequisite_course_id"
  add_foreign_key "referee_courses", "state_associations"
  add_foreign_key "referee_courses", "users", column: "created_by_user_id"
  add_foreign_key "referee_feedbacks", "games"
  add_foreign_key "referee_license_suggestion_rules", "referee_license_levels"
  add_foreign_key "referee_observation_ratings", "referee_observations"
  add_foreign_key "referee_observations", "games"
  add_foreign_key "referee_qualifications", "referee_qualification_types"
  add_foreign_key "referee_qualifications", "referees"
  add_foreign_key "referee_taggings", "referee_tags"
  add_foreign_key "referee_taggings", "referees"
  add_foreign_key "referee_tags", "game_operations"
  add_foreign_key "referees", "referees", column: "merged_into_id"
  add_foreign_key "state_association_checklist_items", "state_associations"
  add_foreign_key "state_association_releases", "game_operations", column: "recipient_game_operation_id"
  add_foreign_key "state_association_releases", "state_associations", column: "grantor_state_association_id"
  add_foreign_key "tablet_highlight_requests", "games", on_delete: :cascade
  add_foreign_key "teams", "clubs"
  add_foreign_key "teams", "leagues"
  add_foreign_key "transfer_requests", "clubs", column: "former_club_id"
  add_foreign_key "transfer_requests", "clubs", column: "requesting_club_id"
  add_foreign_key "transfer_requests", "players"
  add_foreign_key "users", "referees"
end
