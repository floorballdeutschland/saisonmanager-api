# Lizenzen und GF-Datensätze beim Zusammenführen zweier Profile
# (Player#merge_into!, auch in Gegenrichtung über swap_merge_master!).
# Ausgelagert aus Player wegen Metrics/ClassLength.
module PlayerMergeLicenses
  extend ActiveSupport::Concern

  # Grund, mit dem ein offener Zweitlizenz-Antrag beim Zusammenführen endet,
  # wenn die Lizenz auf der anderen Seite schon erteilt war (Fund 30).
  MERGE_DROPPED_REQUEST_REASON = 'Die Lizenz war bereits erteilt (Zusammenführung).'.freeze

  # Lizenzen zusammenführen: bei gleichem team_id UND season_id die History-Arrays
  # mergen (dedupliziert), sonst als eigenständige Lizenz anhängen. Unterschiedliche
  # Saisons desselben Teams bleiben getrennte Einträge.
  # Lizenz-ID der Dublette → ID der Master-Lizenz, in der sie aufgeht (gleiches
  # Team, gleiche Saison; siehe _merge_licenses).
  def _merged_license_id_map(secondary_licenses, master_licenses)
    (secondary_licenses || []).each_with_object({}) do |lic, map|
      existing = (master_licenses || []).find do |l|
        l['team_id'].to_s == lic['team_id'].to_s && l['season_id'].to_s == lic['season_id'].to_s
      end
      sid = self.class.license_entry_id(lic)
      mid = existing && self.class.license_entry_id(existing)
      map[sid.to_s] = mid.to_s if sid && mid
    end
  end

  # Paare der Erst-/Zweitlizenz wandern mit (#1061), damit Tausche und
  # Korrekturen weiter zählen und sich über einen Merge nicht zurücksetzen
  # lassen. Hat der Master im selben Wettbewerb schon ein aktives Paar, wird das
  # der Dublette aufgelöst (zählt weiter als Kombination der Saison).
  def _move_gf_pairs!(master, id_map, user_id)
    GfLicensePair.where(player_id: id).find_each do |pair|
      if pair.active? && GfLicensePair.active_for(master.id, pair.season_id, pair.female)
        pair.dissolve!('merge', by: user_id)
      end
      pair.update!(player_id: master.id,
                   erst_license_id: id_map.fetch(pair.erst_license_id, pair.erst_license_id),
                   zweit_license_id: id_map.fetch(pair.zweit_license_id, pair.zweit_license_id))
    end
  end

  # Zweitlizenz- und Tauschanträge (#1063) ziehen mit, die Lizenz-IDs wie bei
  # den Paaren umgeschrieben. Hat der Master im selben Wettbewerb schon einen
  # offenen Antrag derselben Art, endet der der Dublette (Review 23.12.2026).
  def _move_gf_license_requests!(master, id_map, user_id)
    # Anträge neben einer erteilten Lizenz (Fund 30) hat
    # _close_merge_dropped_requests! vorher geschlossen; sie ziehen nur mit.
    GfLicenseRequest.where(player_id: id).find_each do |request|
      if request.open? &&
         GfLicenseRequest.open.exists?(player_id: master.id, kind: request.kind, season_id: request.season_id,
                                       female: request.female)
        request.close!('withdrawn', by: user_id, reason: 'Profile zusammengeführt')
        closed = true
      end
      # Geht die neue Lizenz in einer Lizenz des Masters auf, gehört deren
      # Verlauf beiden Profilen: dann nicht zurückziehen.
      own_license = !id_map.key?(request.license_id.to_s)
      request.update!(player_id: master.id,
                      license_id: id_map.fetch(request.license_id, request.license_id),
                      existing_license_id: id_map.fetch(request.existing_license_id, request.existing_license_id))
      if closed && own_license
        master.gf_end_request_license!(request, user_id)
      elsif closed
        master.gf_drop_request_marker!(request)
      elsif request.open? && request.second_license?
        master.gf_mark_open_request!(request)
      end
    end
  end

  # Kopien der Dublette verweisen auf ihre Quelle; geht die in einer Lizenz des
  # Masters auf, zeigt der Verweis auf diese (sonst endete die Kopie beim
  # nächsten Speichern als „Quelle fehlt“, Review 23.12.2026).
  def _remap_copy_sources!(merged, id_map)
    Array(merged).each do |lic|
      source = lic.is_a?(Hash) && lic[License::COPIED_FROM_KEY]
      lic[License::COPIED_FROM_KEY] = id_map[source.to_s] if source && id_map[source.to_s]
    end
  end

  # Ein Zweitlizenz-Antrag endet ohne Entscheidung (Merge, Unmerge): Die neue
  # Lizenz endet, sonst bliebe sie „beantragt“ und ließe sich ohne
  # Zustimmungen erteilen. Kostenfrei (Festlegung 23.12.2026): Die Bereinigung
  # durch den Admin löst keine Gebühr aus. Eine nie erteilte Lizenz der
  # laufenden Saison wird kostenfrei abgelehnt, ein nicht versandter
  # Express-Zuschlag entfällt. Nur, wenn die Lizenz noch auf diesen Antrag
  # verweist und kein anderer offener Antrag an ihr hängt.
  #
  # `require_marker: false` beim Trennen eines Antrags über beide Profile: Der
  # Verweis stand an der Kopie im Master, die Lizenz der Dublette kommt ohne
  # ihn zurück.
  def gf_end_request_license!(request, user_id, require_marker: true)
    return unless request.second_license?
    return if GfLicenseRequest.open.where(player_id: id, license_id: request.license_id.to_s).exists?

    license = license_by_id(request.license_id)
    return unless license && gf_base_status(license) == License::REQUESTED
    return if require_marker && license[GfLicenseRequest::LICENSE_KEY].to_s != request.id.to_s

    license.delete(GfLicenseRequest::LICENSE_KEY)
    free = License.free_rejectable?(license)
    entry = { 'license_status_id' => free ? License::DENIED : License::WITHDRAWN, 'created_by' => user_id,
              'created_at' => Time.current.iso8601, 'reason' => request.decision_reason }
    entry[License::FREE_REJECTION_KEY] = true if free
    if license['express'].present? && !request.express_announced?
      license['express'] = false
      entry[License::EXPRESS_WAIVED_KEY] = true
    end
    (license['history'] ||= []) << entry
    save!(validate: false)
  end

  # Verweis auf einen beendeten Antrag entfernen (die Lizenz der Dublette ging
  # in einer Lizenz des Masters auf, _merge_license_extras! hat ihn übernommen).
  def gf_drop_request_marker!(request)
    license = license_by_id(request.license_id)
    return unless license && license[GfLicenseRequest::LICENSE_KEY].to_s == request.id.to_s

    license.delete(GfLicenseRequest::LICENSE_KEY)
    save!(validate: false)
  end

  def _merge_licenses(secondary_licenses, master_licenses)
    result = (master_licenses || []).map(&:deep_dup)

    (secondary_licenses || []).map(&:deep_dup).each do |lic|
      existing = result.find do |l|
        l['team_id'].to_s == lic['team_id'].to_s && l['season_id'].to_s == lic['season_id'].to_s
      end
      if existing
        # Sortiert wird ueber LicenseEffectiveStatus.sort_key, also nach geparstem
        # Zeitpunkt und erst bei Gleichstand nach der Zeichenkette -- derselbe
        # Schluessel, mit dem die Leser den juengsten Eintrag bestimmen. Genau hier treffen die Verlaufseintraege zweier Profile aufeinander,
        # und damit die Stelle im Bestand, an der verschiedene UTC-Offsets am
        # wahrscheinlichsten sind: "…T23:59+02:00" steht lexikalisch VOR "…T22:25+00:00" und
        # ist doch der spaetere Zeitpunkt. Da der geltende Lizenzstatus ueberall als der
        # LETZTE Eintrag gelesen wird, koennte eine geloeschte Lizenz sonst aus der
        # Zusammenlegung wieder als erteilt hervorgehen. Ein unlesbarer Zeitstempel sortiert
        # nach vorn, wie vorher auch.
        dropped_side = _merge_split_unapproved!(existing, lic)
        existing['history'] = ((existing['history'] || []) + (lic['history'] || []))
                              .uniq { |h| [h['created_at'].to_s, h['license_status_id'].to_s] }
                              .sort_by { |h| LicenseEffectiveStatus.sort_key(h) }
        _merge_license_extras!(existing, lic, dropped_side:)
      else
        if result.any? { |l| self.class.license_entry_id(l) && self.class.license_entry_id(l) == self.class.license_entry_id(lic) }
          # Gleiche ID, anderes Team (api#1065): Der Master hätte danach zwei Lizenzen
          # mit derselben ID, und Kopien, Paare und die Rückabwicklung des Merges
          # zeigten auf die falsche. Kommt im Bestand nicht vor; lieber verweigern.
          raise ArgumentError, "Lizenz-ID #{self.class.license_entry_id(lic).to_s[0, 8]} steht an beiden Profilen " \
                               'in verschiedenen Teams; bitte vor dem Zusammenführen prüfen'
        end
        result << lic
      end
    end

    result
  end

  # Ist genau eine der beiden Lizenzen (gleiches Team, gleiche Saison) erteilt
  # und die andere ein nie erteilter Antrag, bleibt sie erteilt (Fund 30,
  # Staging-Test 28.12.2026): Ein jüngerer „beantragt“-Eintrag der anderen
  # Seite stand sonst nach dem Sortieren oben und stufte die erteilte Lizenz
  # zurück. Die Einträge der beantragten Seite, die nach der Erteilung liegen,
  # wandern deshalb nicht in `history`, sondern nach `merge_dropped_history`
  # (nachvollziehbar, aber ohne Wirkung); Sperrstempel bleiben im Verlauf.
  # Antragsverweis und offener Zweitlizenz-Antrag der beantragten Seite enden
  # in jedem Fall, auch wenn ihr Antrag vor der Erteilung lag: Die Lizenz ist
  # erteilt, der Antrag hat keinen Gegenstand mehr.
  #
  # Maßgeblich ist der Basisstatus ohne Sperrstempel. Eine spätere Entscheidung
  # der anderen Seite (gelöscht, abgelehnt, zurückgezogen, Transfer) gilt wie
  # bisher, ebenso alles an einer Seite, die schon einmal erteilt war (etwa die
  # weitergeschriebene Kopie am alten Master, swap_merge_master!). Symmetrisch,
  # weil swap_merge_master! dieselbe Funktion in Gegenrichtung nutzt.
  #
  # Gibt die beantragte Seite (:master bzw. :secondary) zurück, sonst nil.
  def _merge_split_unapproved!(existing, lic)
    master_base = LicenseEffectiveStatus.base_entry(existing)
    secondary_base = LicenseEffectiveStatus.base_entry(lic)
    master_approved = _merge_base_status(master_base) == License::APPROVED
    secondary_approved = _merge_base_status(secondary_base) == License::APPROVED
    return nil if master_approved == secondary_approved

    approved = master_approved ? master_base : secondary_base
    loser = master_approved ? lic : existing
    return nil unless approved
    return nil unless _merge_base_status(master_approved ? secondary_base : master_base) == License::REQUESTED
    return nil if License.ever_approved?(loser)

    approved_key = LicenseEffectiveStatus.sort_key(approved)
    later, kept = Array(loser['history']).partition do |h|
      h['license_status_id'].to_i != License::SUSPENDED &&
        (LicenseEffectiveStatus.sort_key(h) <=> approved_key).to_i.positive?
    end
    loser['history'] = kept
    existing['merge_dropped_history'] =
      (Array(existing['merge_dropped_history']) + Array(lic['merge_dropped_history']) + later)
      .uniq { |h| [h['created_at'].to_s, h['license_status_id'].to_s] }
    existing.delete('merge_dropped_history') if existing['merge_dropped_history'].empty?
    request_id = loser[GfLicenseRequest::LICENSE_KEY]
    (@merge_dropped_request_ids ||= []) << request_id.to_s if request_id.present?
    master_approved ? :secondary : :master
  end

  def _merge_base_status(entry)
    entry ? entry['license_status_id'].to_i : nil
  end

  # Offene Zweitlizenz-Anträge der beantragten Seite neben einer erteilten
  # Lizenz (siehe _merge_split_unapproved!) enden: Die Lizenz war schon
  # erteilt. Die Lizenz selbst bleibt unberührt. Vor dem Umhängen der Anträge.
  def _close_merge_dropped_requests!(master, user_id)
    ids = Array(@merge_dropped_request_ids).uniq
    @merge_dropped_request_ids = nil
    return if ids.empty?

    GfLicenseRequest.open.where(id: ids, player_id: [id, master.id]).find_each do |request|
      request.close!('withdrawn', by: user_id, reason: MERGE_DROPPED_REQUEST_REASON)
    end
  end

  # Bei gleichem Team und gleicher Saison übernahm `_merge_licenses` früher nur den
  # Statusverlauf. Erst-/Zweitlizenz-Rolle, ihr Verlauf (auch Tauscheinträge),
  # Gültigkeit und Express-Kennzeichen der Dublette gingen verloren (api#1065).
  # Über einen Merge ließe sich so der Tauschzähler aus #891 zurücksetzen.
  #
  # `dropped_side`: die beantragte Seite neben einer erteilten Lizenz (Fund 30,
  # _merge_split_unapproved!). Von ihr kommen weder Express-Kennzeichen (ihr
  # Antrag wurde nie erteilt, ein Zuschlag fällt nicht an) noch Antragsverweis.
  def _merge_license_extras!(existing, lic, dropped_side: nil)
    history = Array(existing['gf_role_history']) + Array(lic['gf_role_history'])
    if history.any?
      existing['gf_role_history'] = history.uniq { |h| [h['created_at'].to_s, h['gf_role'].to_s, h['source'].to_s] }
                                           .sort_by { |h| h['created_at'].to_s }
    end
    existing['gf_role'] = lic['gf_role'] if existing['gf_role'].blank? && lic['gf_role'].present?
    if lic['valid_until'].present? && (existing['valid_until'].blank? || lic['valid_until'].to_s > existing['valid_until'].to_s)
      existing['valid_until'] = lic['valid_until']
    end
    if dropped_side == :master
      existing['express'] = lic['express'] || false
    elsif dropped_side.nil? && existing['express'].blank? && lic['express'].present?
      existing['express'] = lic['express']
    end
    # Antragsverweis (#1063): Ein mitgezogener offener Antrag zeigt nach dem
    # Umschreiben auf diese Lizenz; ohne Verweis gälte sie als spielberechtigt.
    # Der Verweis der beantragten Seite neben einer erteilten Lizenz entfällt,
    # ihr Antrag endet (_close_merge_dropped_requests!).
    key = GfLicenseRequest::LICENSE_KEY
    existing.delete(key) if dropped_side == :master
    if dropped_side.nil? && lic['merge_dropped_history'].present?
      existing['merge_dropped_history'] = (Array(existing['merge_dropped_history']) + lic['merge_dropped_history'])
                                          .uniq { |h| [h['created_at'].to_s, h['license_status_id'].to_s] }
    end
    existing[key] = lic[key] if dropped_side.nil? && existing[key].blank? && lic[key].present?
  end

  private :_merged_license_id_map, :_move_gf_pairs!, :_move_gf_license_requests!, :_remap_copy_sources!,
          :_merge_licenses, :_merge_split_unapproved!, :_merge_base_status, :_close_merge_dropped_requests!,
          :_merge_license_extras!
end
