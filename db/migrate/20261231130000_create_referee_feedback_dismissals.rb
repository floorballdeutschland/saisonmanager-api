# Bewusst ausgeblendetes Schiri-Feedback: Das Spiel zählt für die Mannschaft
# nicht mehr als offene Aufgabe, die Abgabe bleibt möglich.
class CreateRefereeFeedbackDismissals < ActiveRecord::Migration[7.2]
  def change
    create_table :referee_feedback_dismissals do |t|
      t.bigint :game_id, null: false
      t.bigint :team_id, null: false
      t.bigint :dismissed_by_user_id

      t.timestamps
    end

    add_index :referee_feedback_dismissals, %i[game_id team_id], unique: true
    add_index :referee_feedback_dismissals, :team_id
  end
end
