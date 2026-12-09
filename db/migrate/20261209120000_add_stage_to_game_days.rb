# Phase je Spieltag (#1007): Runde, Achtelfinale … Finale. Gilt je
# Spieltagsnummer einer Liga (GameDay#sync_stage_to_siblings) und beschriftet
# die Reiter statt „N. Spieltag“ (League#game_day_title).
class AddStageToGameDays < ActiveRecord::Migration[7.2]
  def change
    add_column :game_days, :stage, :string,
               comment: 'Phase (#1007): round, round_of_16, quarterfinal, semifinal, final; leer = N. Spieltag'
  end
end
