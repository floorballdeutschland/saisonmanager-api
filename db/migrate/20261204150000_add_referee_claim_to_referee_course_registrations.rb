# Oeffentliche Kursanmeldung: Passen Lizenznummer und Geburtsdatum zu einem
# Schiri, die eingegebene Adresse aber nicht, bekommt die hinterlegte Adresse
# einen eigenen Link, mit dem der Schiri die Anmeldung seinem Profil zuordnet.
# Gespeichert wird nur der SHA-256-Digest des Links.
class AddRefereeClaimToRefereeCourseRegistrations < ActiveRecord::Migration[7.2]
  def change
    add_column :referee_course_registrations, :referee_claim_token_digest, :string
    add_column :referee_course_registrations, :referee_claim_expires_at, :datetime
    add_column :referee_course_registrations, :referee_claim_referee_id, :bigint
    add_column :referee_course_registrations, :referee_claimed_at, :datetime
    add_index :referee_course_registrations, :referee_claim_token_digest, unique: true,
                                                       name: 'index_course_registrations_on_referee_claim_digest'
  end
end
