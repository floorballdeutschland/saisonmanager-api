# Fortführungen einer Liga (api#1065, Vorarbeit zu #891): Art der Fortführung,
# Pflicht der Quellligen und die Zuordnung der Mannschaften zu ihren
# Vorrundenteams. Die Quellligen selbst und die Heuristik der Zuordnung stehen in
# LeaguePrerounds.
module LeagueContinuation
  extend ActiveSupport::Concern

  # Art der Fortführung (api#1065). Eine Fortführung setzt eine oder mehrere
  # Hauptrunden fort; ihre Lizenzen sind die der Hauptrunde. In der Regel spielt
  # dieselbe Mannschaft weiter (über `cup_leagues`), eine eigene Mannschaft mit
  # kopierten Lizenzen ist die Ausnahme.
  #
  #   playoff              Playoff/Playdown
  #   placement            Platzierungs-, Meister- oder Zwischenrunde
  #   relegation           Relegation (auch aus mehreren Ligen, z. B. 1./2. FBL)
  #   league_championship  Meisterschaft im Ligenwettbewerb (z. B. RL-Meisterschaft)
  #   dm                   Deutsche Meisterschaft (Endrunde)
  #   trophy               Trophy (Auswahlmannschaften, keine Vorrunde)
  #
  # #891 liest die Art: DM und Trophy zählen nicht für die Grenze von zwei
  # GF-Lizenzen, die übrigen gehören zum Ligenwettbewerb ihrer Hauptrunde.
  CONTINUATION_TYPES = %w[playoff placement relegation league_championship dm trophy].freeze

  # Arten, die ohne Quellligen nicht angelegt werden dürfen. DM und Trophy
  # ausgenommen: Die DM nimmt Teams aus vielen Ligen auf, die Trophy hat keine.
  CONTINUATION_TYPES_WITH_SOURCES = %w[playoff placement relegation league_championship].freeze

  # Namen, die nach einer Fortführung klingen (#1079). Grundlage der Regeln in
  # leagues:set_continuation_types und der Meldung E in
  # leagues:check_continuation_chains.
  CONTINUATION_NAME_PATTERN =
    /trophy|meisterschaft|relegation|play-?offs?|play-?downs?|meisterrunde|platzierung|zwischenrunde/i

  included do
    validates :continuation_type, inclusion: { in: CONTINUATION_TYPES }, allow_blank: true
    validate :continuation_sources_present
  end

  def continuation?
    continuation_type.present?
  end

  # Übersicht je Mannschaft dieser Fortführung (api#1065) für die Ligamaske:
  #
  #   form: 'same_team'  – die Hauptrundenmannschaft spielt selbst mit (cup_leagues),
  #                        ihre Lizenzen gelten, es gibt nichts zu kopieren
  #         'mapped'     – eigene Mannschaft, Vorrundenteam gespeichert
  #         'unmapped'   – eigene Mannschaft ohne gespeicherte Zuordnung; `proposal`
  #                        nennt den Vorschlag der Heuristik (oder nil)
  #         'new_team'   – eigene Mannschaft, als „neu, ohne Vorrunde“ gekennzeichnet
  #                        (#1079): eigene Hauptrunde, nichts zu kopieren
  #         'no_preround'– die Liga hat keine Quellligen
  #
  # `chain_gap` (#1079): Das zugeordnete Vorrundenteam spielt selbst als eigene
  # Mannschaft in einer Fortführung, hat dort aber keine gespeicherte Zuordnung.
  # Dann endet die Kette eines Antrags an der Zwischenstufe.
  #
  # Eine Mannschaft gilt als „dieselbe“, wenn sie nur über `cup_leagues` in dieser
  # Liga steht, ihre Hauptliga also eine andere ist.
  def continuation_team_overview
    source_ids = preround_league_ids
    current = teams.to_a
    pre_teams = source_ids.empty? ? [] : all_preround_teams
    ActiveRecord::Associations::Preloader.new(records: pre_teams, associations: :league).call
    pre_by_id = pre_teams.index_by(&:id)
    proposals = source_ids.empty? ? {} : preround_team_matches(preround_teams: pre_teams, current_teams: current)

    current.sort_by { |t| t.name.to_s }.map do |team|
      form, preround = if source_ids.empty?
                         ['no_preround', nil]
                       elsif team.league_id != id
                         ['same_team', team]
                       elsif team.without_preround?
                         ['new_team', nil]
                       elsif team.preround_team_id && pre_by_id[team.preround_team_id]
                         ['mapped', pre_by_id[team.preround_team_id]]
                       else
                         ['unmapped', nil]
                       end
      proposal = form == 'unmapped' ? proposals[team.id] : nil
      {
        team_id: team.id, name: team.name, club_id: team.club_id, form:,
        preround_team_id: preround&.id, preround_team_name: preround&.name, preround_league_id: preround&.league_id,
        proposal_team_id: proposal&.id, proposal_team_name: proposal&.name,
        chain_gap: form == 'mapped' && continuation_chain_gap?(preround)
      }
    end
  end

  private

  # Spielt das Vorrundenteam als eigene Mannschaft in einer Fortführung, ohne
  # dort zugeordnet zu sein? (#1079)
  def continuation_chain_gap?(pre)
    lg = pre&.league
    return false if lg.nil? || lg.preround_league_ids.empty?

    pre.preround_team_id.blank?
  end

  # Relegation, Platzierungsrunde, Playoff und RL-Meisterschaft brauchen Quellligen
  # (api#1065). Geprüft nur, wenn Art oder Quellligen sich ändern: Altligen ohne Art
  # bleiben speicherbar.
  def continuation_sources_present
    return unless CONTINUATION_TYPES_WITH_SOURCES.include?(continuation_type)
    return unless will_save_change_to_continuation_type? || will_save_change_to_league_ids_preround?
    return if preround_league_ids.any?

    errors.add(:league_ids_preround, 'muss für diese Art der Fortführung mindestens eine Quellliga (Vorrunde) enthalten')
  end
end
