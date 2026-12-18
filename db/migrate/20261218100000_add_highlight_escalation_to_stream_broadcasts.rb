# Eskalation des Links zum Kalibrieren der Highlights an den Bundesligarat:
# Ist eine Übertragung im FD-Spielbetrieb 24 Stunden nach dem ersten Link noch nicht kalibriert,
# bekommt der Bundesligarat einen eigenen Link (siehe TabletHighlightLinks).
#
# - `stream_broadcasts.highlight_escalated_at`: wann der Wächter für diese
#   Übertragung eskaliert hat. Je Übertragung höchstens einmal.
# - `tablet_highlight_requests.escalation`: die Anfrage stammt aus der
#   Eskalation. Davon hängt nur der Text der Mail ab.
class AddHighlightEscalationToStreamBroadcasts < ActiveRecord::Migration[8.1]
  def change
    add_column :stream_broadcasts, :highlight_escalated_at, :datetime,
               comment: 'Highlight-Link an den Bundesligarat eskaliert; NULL = noch nicht'
    add_column :tablet_highlight_requests, :escalation, :boolean,
               null: false, default: false,
               comment: 'Eskalation: nach 24 h nicht kalibriert, ging an den Bundesligarat'
  end
end
