# Kopien von Lizenzen in Fortführungen (api#891 Abschnitt 7).
#
# Eine Kopie ist dieselbe Lizenz in der Fortführung: Sie verweist mit
# `copied_from_license_id` immer auf die ursprüngliche Lizenz der Hauptrunde,
# trägt keine eigene Rolle, wird nicht abgerechnet und folgt dem Status der
# Quelle (PlayerGfRoles#reconcile_gf_copies).
#
# Ein Antrag in einer Fortführung mit gespeichertem Vorrundenteam entsteht am
# Vorrundenteam und trägt `copy_to_team_ids`; nach der Erteilung legt
# `materialize_license_copies` die Kopien an.
module PlayerLicenseCopies
  extend ActiveSupport::Concern

  COPY_TO_KEY = 'copy_to_team_ids'.freeze

  # Ursprüngliche Lizenz: bei einer Kopie (auch mehrstufig) die Quelle.
  def original_license(license)
    seen = Set.new
    current = license
    while (source_id = current[License::COPIED_FROM_KEY]).present? && seen.add?(source_id)
      source = license_by_id(source_id)
      break unless source

      current = source
    end
    current
  end

  def build_license_copy(source, team, user_id)
    league = team.league
    {
      'id' => SecureRandom.uuid,
      'team_id' => team.id,
      'season_id' => league&.season_id || source['season_id'],
      'league_class_id' => league&.league_class_id,
      License::COPIED_FROM_KEY => self.class.license_entry_id(original_license(source)),
      'history' => [{
        'license_status_id' => License::APPROVED,
        'created_by' => user_id,
        'created_at' => Time.current.iso8601
      }]
    }
  end

  # Hat die Person für die Mannschaft schon eine aktive Lizenz (Basis-Status)?
  def active_license_for_team?(team_id)
    Array(licenses).any? do |l|
      l.is_a?(Hash) && l['team_id'].to_i == team_id.to_i &&
        License::ACTIVE_STATUSES.include?(LicenseEffectiveStatus.base_status_id(l))
    end
  end

  # Legt nach der Erteilung die vorgemerkten Kopien an (mutiert, speichert nicht).
  def materialize_license_copies(license, user_id)
    team_ids = Array(license.delete(COPY_TO_KEY)).map(&:to_i).uniq
    team_ids.each do |team_id|
      next if active_license_for_team?(team_id)

      team = Team.find_by(id: team_id)
      licenses << build_license_copy(license, team, user_id) if team
    end
  end

  private

  # Kopien folgen dem Status ihrer Quelle (Abschnitt 7): Wird die Quelle
  # endgültig ungültig, wird die Kopie es auch; wird sie zurückgesetzt, ist die
  # Kopie wieder beantragt; wird sie wieder erteilt, gilt die so beendete bzw.
  # zurückgesetzte Kopie wieder. Der Eintrag trägt `source_follow`, damit nur
  # dieser Weg zurückgenommen wird. Ein Transfer entwertet Quelle und Kopie
  # einzeln; lebt die Quelle per Reaktivierung wieder auf, folgt die Kopie
  # auch dann. Fehlt die Quelle (gelöscht), endet die Kopie (Review
  # 23.12.2026).
  def reconcile_gf_copies(relevant, user_id)
    relevant.each do |copy|
      next unless gf_copy?(copy)

      source = license_by_id(copy[License::COPIED_FROM_KEY])
      if source
        follow_source_status(copy, gf_base_status(source), user_id)
      elsif License::ACTIVE_STATUSES.include?(gf_base_status(copy))
        append_follow_entry(copy, License::DELETED, 'Quelllizenz entfernt (Fortführung)', user_id)
      end
    end
  end

  def follow_source_status(copy, source_status, user_id)
    copy_entry = LicenseEffectiveStatus.base_entry(copy)
    copy_status = copy_entry&.dig('license_status_id').to_i
    if PlayerGfRoles::TERMINAL_REASONS.key?(source_status) && License::ACTIVE_STATUSES.include?(copy_status)
      append_follow_entry(copy, source_status, 'Quelllizenz ungültig (Fortführung)', user_id)
    elsif source_status == License::REQUESTED && copy_status == License::APPROVED
      append_follow_entry(copy, License::REQUESTED, 'Quelllizenz zurückgesetzt (Fortführung)', user_id)
    elsif source_status == License::APPROVED && copy_follows_back?(copy_entry, copy_status)
      append_follow_entry(copy, License::APPROVED, 'Quelllizenz wieder gültig (Fortführung)', user_id)
    end
  end

  def copy_follows_back?(copy_entry, copy_status)
    return false unless copy_status == License::REQUESTED || PlayerGfRoles::TERMINAL_REASONS.key?(copy_status)

    copy_entry&.dig('source_follow').present? || copy_status == License::TRANSFER
  end

  def append_follow_entry(copy, status_id, reason, user_id)
    (copy['history'] ||= []) << {
      'license_status_id' => status_id,
      'reason' => reason,
      'source_follow' => true,
      'created_by' => user_id,
      # Mit Sekundenbruchteilen: Folgt der Eintrag im selben Speichern auf
      # einen Eintrag derselben Sekunde, muss er trotzdem der jüngste sein.
      'created_at' => Time.current.iso8601(6)
    }
  end
end
