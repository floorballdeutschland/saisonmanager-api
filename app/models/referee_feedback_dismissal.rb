# frozen_string_literal: true

# Ein Spiel, zu dem eine Mannschaft das Schiri-Feedback bewusst ausgeblendet
# hat. Gilt für alle, die die Mannschaft betreuen, und ist jederzeit
# zurückzunehmen. Reine Ansichtssache: Die Abgabe bleibt möglich, auch über den
# Einmal-Link, und das Spiel gilt nicht als abgegeben.
class RefereeFeedbackDismissal < ApplicationRecord
  belongs_to :game
  belongs_to :team
  belongs_to :dismissed_by, class_name: 'User', foreign_key: :dismissed_by_user_id, optional: true
end
