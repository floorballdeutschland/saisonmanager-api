# Zweitlizenz-Antrag und Tauschantrag im SM, Kontingent je Spielbetrieb (#1063).
class CreateGfLicenseRequests < ActiveRecord::Migration[7.2]
  def change
    create_table :gf_license_requests do |t|
      t.string :kind, null: false # second_license | swap
      t.string :status, null: false, default: 'pending_consents'
      t.integer :player_id, null: false
      t.integer :season_id, null: false
      t.boolean :female, null: false, default: false
      # Zweitlizenz-Antrag: neue Lizenz (Antrag) und bestehende Lizenz; Tausch:
      # die beiden Lizenzen des Paars.
      t.string :license_id
      t.integer :team_id
      t.string :existing_license_id
      t.integer :existing_team_id
      # Rolle der neuen Lizenz (Zweitlizenz-Antrag), beim Tausch leer.
      t.string :requested_role
      t.bigint :gf_license_pair_id
      t.integer :requesting_club_id
      t.integer :requested_by
      t.datetime :decided_at
      t.integer :decided_by
      t.string :decision_reason
      t.jsonb :data, null: false, default: {}
      t.timestamps
      t.index %i[player_id season_id female status], name: 'index_gf_license_requests_on_competition'
      t.index :license_id
      t.index :existing_license_id
    end

    create_table :gf_license_consents do |t|
      t.references :gf_license_request, null: false, foreign_key: true
      # person | home_club | other_club | game_operation
      t.string :party, null: false
      t.integer :club_id
      t.integer :game_operation_id
      t.string :status, null: false, default: 'pending' # pending | given | refused
      t.string :email
      t.string :token_digest
      t.string :via # link | sm | upload
      t.datetime :decided_at
      t.integer :decided_by
      t.string :reason
      t.datetime :last_sent_at
      t.string :last_sent_to
      t.timestamps
      t.index :token_digest, unique: true
      t.index %i[party status]
    end

    change_table :settings, bulk: true do |t|
      t.boolean :gf_license_requests_enabled, null: false, default: false
      t.integer :gf_quota_limit, default: 6
      t.integer :gf_quota_top_limit, default: 2
      t.string :gf_quota_top_classes, array: true, null: false, default: %w[1fbl 2fbl]
      t.boolean :gf_quota_u19_not_counted, null: false, default: true
      t.boolean :gf_quota_u19_second_allowed, null: false, default: true
    end

    change_table :state_associations, bulk: true do |t|
      t.integer :gf_quota_limit
      t.integer :gf_quota_top_limit
      t.string :gf_quota_top_classes, array: true, null: false, default: []
      t.boolean :gf_quota_u19_not_counted, null: false, default: true
      t.boolean :gf_quota_u19_second_allowed, null: false, default: true
    end
  end
end
