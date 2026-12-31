require 'json'
require_relative 'pseudonymizer'

module Staging
  # Pseudonymisiert einen frisch eingespielten Prod-Klon auf der Staging-DB
  # (rake staging:pseudonymize, aufgerufen von saisonmanager-docker:
  # scripts/staging-db-refresh.sh direkt nach dem Restore).
  #
  # Geändert wird:
  # - Nachnamen (Vornamen bleiben), überall wo sie stehen: Spieler, Schiris,
  #   Kursanmeldungen und -ergebnisse, Spielbericht-Schnappschuss
  #   (games.players), Schiri-/Zeitnehmer-/Trainerfelder im Spielbericht,
  #   Feedback, Beobachtungen, Ansprechpartner.
  # - Geburtsdaten: Jahr bleibt, Tag und Monat neu.
  # - Mailadressen (außer users): Vorname.Ersatzname.kürzel@staging.saisonmanager.de
  # - Schiri-Wohnadressen (Straße), Telefonnummern, Rechnungsadressen, IPs.
  # - Freitexte, in denen Namen oder Disziplinarisches stehen können.
  # Gelöscht wird: versions (PaperTrail hält alte Klarnamen), email_logs,
  # stream_credentials (YouTube-Zugang der Produktion).
  #
  # Bewusst NICHT geändert: users (Konten von Admin/SBK/RSK, nach
  # staging:prune_limited_users ohnehin wenige), Vereine, Hallen, Verbände.
  #
  # Geschrieben wird per SQL, ohne Modelle: keine Callbacks, keine
  # Validierungen, keine neuen PaperTrail-Einträge.
  class Pseudonymization
    PLACEHOLDER = '[Freitext auf Staging entfernt]'.freeze
    BATCH = 1000

    # Freitexte, die komplett durch PLACEHOLDER ersetzt werden (nur wenn befüllt).
    FREE_TEXTS = {
      'games' => %w[record_comment special_event_string referee_notes report_review_comment],
      'game_day_referee_confirmations' => %w[comment],
      'game_day_team_confirmations' => %w[comment],
      'players' => %w[public_last_name_hidden_reason],
      'player_change_requests' => %w[rejection_reason],
      'player_suspensions' => %w[reason],
      'transfer_requests' => %w[rejection_reason revocation_reason],
      'referee_change_requests' => %w[reason decision_note],
      'referee_club_exclusion_requests' => %w[reason decision_note],
      'referee_club_exclusions' => %w[reason],
      'referee_course_registrations' => %w[remarks club_decline_reason],
      'referee_course_results' => %w[rejection_reason],
      'referee_feedbacks' => %w[line_comment communication_comment general_comment],
      'referee_observations' => %w[match_description stick_play_comment physical_play_comment
                                   penalty_line_comment game_management_comment other_matters final_comments],
      'api_key_applications' => %w[decision_note],
      # Zweitlizenz-/Tauschantrag (#1063): Gründe und Begründungen.
      'gf_license_consents' => %w[reason document_reject_reason],
      'gf_license_requests' => %w[decision_reason],
      # Spielberechtigung durch die SBK FD (#1062), Review 30.12.2026.
      'round_eligibility_grants' => %w[reason]
    }.freeze

    # Tabellen, die auf Staging leer sein sollen.
    PURGE = %w[versions email_logs stream_credentials].freeze

    # Feste Gründe der Erst-/Zweitlizenz-Ereignisse und des Rollenverlaufs.
    # Eine Liste statt eines Musters: Ein einzelnes kleingeschriebenes Wort als
    # Freitext (etwa ein Nachname) käme sonst durch.
    # Die Gründe aus PlayerGfRoles kommen erst beim Lauf dazu: Die Datei wird
    # schon beim Laden der Rake-Tasks gelesen, vor dem Autoloading.
    GF_FIXED_REASONS = %w[legacy season_end season_switch_reverted reapproved reclassified transfer merge unmerge
                          admin_release not_league not_adult license_removed].freeze

    # JSON-Schlüssel mit Nachnamen bzw. mit Namen in Freitextform.
    LAST_NAME_KEY = /\A(player_name|nachname|last_name|.+_last_name)\z/
    NAME_STRING_KEY = /\A(ausbilder|coach\d*_string)\z/
    DATE_KEY = /\A(geburtsdatum|birthdate)\z/

    attr_reader :pseudonymizer

    def initialize(pseudonymizer: Pseudonymizer.new, connection: ActiveRecord::Base.connection, log: ->(msg) { puts msg })
      @p = @pseudonymizer = pseudonymizer
      @conn = connection
      @log = log
    end

    def run!
      sample = take_sample

      people
      courses
      games
      feedback_and_observations
      contacts
      free_texts
      purge

      verify!(sample)
    end

    private

    attr_reader :p, :conn

    # --- Personen ---------------------------------------------------------

    def people
      rewrite('players', %w[first_name last_name birthdate email deactivation_reason licenses],
              jsonb: %w[licenses]) do |r|
        fake = p.last_name(r['last_name'])
        { 'last_name' => fake,
          'birthdate' => p.birthdate(r['birthdate'], r['first_name'], r['last_name']),
          'email' => p.person_email(r['email'], r['first_name'], fake),
          'deactivation_reason' => reason(r['deactivation_reason']),
          'licenses' => license_reasons(r['licenses']) }
      end

      rewrite('player_change_requests', %w[correction_type new_value]) do |r|
        change_request_value(r, 'last_name', 'birthdate')
      end

      rewrite('referees', %w[vorname nachname geburtsdatum email strasse hausnummer telefonnummer]) do |r|
        fake = p.last_name(r['nachname'])
        { 'nachname' => fake,
          'geburtsdatum' => p.birthdate(r['geburtsdatum'], r['vorname'], r['nachname']),
          'email' => p.person_email(r['email'], r['vorname'], fake),
          'strasse' => r['strasse'].presence && 'Musterstraße',
          'hausnummer' => r['hausnummer'].presence && ((r['id'].to_i % 99) + 1).to_s,
          'telefonnummer' => phone(r['telefonnummer'], r['id']) }
      end

      rewrite('referee_change_requests', %w[correction_type new_value]) do |r|
        change_request_value(r, 'nachname', 'geburtsdatum')
      end

      rewrite('merge_logs', %w[object_type master_id merged_id master_label merged_label]) do |r|
        { 'master_label' => r['master_label'].presence && "#{r['object_type']} #{r['master_id']}",
          'merged_label' => r['merged_label'].presence && "#{r['object_type']} #{r['merged_id']}" }
      end
    end

    def courses
      rewrite('referee_course_registrations',
              %w[vorname nachname geburtsdatum email telefon guardian_name guardian_email billing_address consent_ip
                 match_candidates custom_answers],
              jsonb: %w[match_candidates custom_answers]) do |r|
        fake = p.last_name(r['nachname'])
        guardian = p.name_string(r['guardian_name'])
        { 'nachname' => fake,
          'geburtsdatum' => p.birthdate(r['geburtsdatum'], r['vorname'], r['nachname']),
          'email' => p.person_email(r['email'], r['vorname'], fake),
          'telefon' => phone(r['telefon'], r['id']),
          'guardian_name' => guardian,
          'guardian_email' => p.person_email(r['guardian_email'], p.first_token(guardian),
                                             guardian.to_s.split(/\s+/).last),
          'billing_address' => r['billing_address'].presence && "Musterstraße 1\n12345 Musterstadt",
          'consent_ip' => nil,
          'match_candidates' => names_in_json(r['match_candidates']),
          'custom_answers' => custom_answers(r['custom_answers']) }
      end

      result_columns = %w[csv master_by_importer master_final].flat_map do |set|
        prefix, suffix = result_affixes(set)
        %w[vorname nachname geburtsdatum email].map { |f| "#{prefix}#{f}#{suffix}" }
      end
      rewrite('referee_course_results', result_columns + %w[course_data import_warnings],
              jsonb: %w[course_data import_warnings]) do |r|
        changes = { 'course_data' => names_in_json(r['course_data']),
                    'import_warnings' => without_raw(r['import_warnings']) }
        %w[csv master_by_importer master_final].each do |set|
          prefix, suffix = result_affixes(set)
          col = ->(f) { "#{prefix}#{f}#{suffix}" }
          fake = p.last_name(r[col['nachname']])
          changes[col['nachname']] = fake
          changes[col['geburtsdatum']] = p.birthdate(r[col['geburtsdatum']], r[col['vorname']], r[col['nachname']])
          changes[col['email']] = p.person_email(r[col['email']], r[col['vorname']], fake)
        end
        changes
      end

      rewrite('referee_course_imports', %w[skipped_duplicates], jsonb: %w[skipped_duplicates]) do |r|
        { 'skipped_duplicates' => names_in_json(r['skipped_duplicates']) }
      end
    end

    # csv_vorname, master_vorname_by_importer, master_vorname_final
    def result_affixes(set)
      case set
      when 'csv' then ['csv_', '']
      when 'master_by_importer' then %w[master_ _by_importer]
      else %w[master_ _final]
      end
    end

    # --- Spielberichte ----------------------------------------------------

    def games
      name_strings = %w[referee1_string referee2_string nominated_referee_string time_keeper_string record_keeper_string]
      json = %w[players home_team_coaches guest_team_coaches]
      rewrite('games', name_strings + json, jsonb: json) do |r|
        changes = name_strings.to_h { |c| [c, p.name_string(r[c])] }
        json.each { |c| changes[c] = names_in_json(r[c]) }
        changes
      end
    end

    def feedback_and_observations
      rewrite('referee_feedbacks', %w[referee_names submitted_by_email]) do |r|
        { 'referee_names' => p.name_string(r['referee_names']),
          'submitted_by_email' => p.generic_email(r['submitted_by_email'], 'feedback') }
      end
      rewrite('referee_feedback_invitations', %w[email]) do |r|
        { 'email' => p.generic_email(r['email'], 'feedback') }
      end
      rewrite('referee_observations', %w[coach_name]) { |r| { 'coach_name' => p.name_string(r['coach_name']) } }
      rewrite('referee_observation_ratings', %w[referee_name]) do |r|
        { 'referee_name' => p.name_string(r['referee_name']) }
      end
    end

    # --- Kontaktdaten ohne Personendatensatz ------------------------------

    def contacts
      rewrite('clubs', %w[contact_email]) { |r| { 'contact_email' => p.generic_email(r['contact_email'], 'verein') } }
      rewrite('teams', %w[contact_person contact_email feedback_contact_email]) do |r|
        { 'contact_person' => p.name_string(r['contact_person']),
          'contact_email' => p.generic_email(r['contact_email'], 'team'),
          'feedback_contact_email' => p.generic_email(r['feedback_contact_email'], 'team') }
      end
      rewrite('referee_courses', %w[contact_email]) do |r|
        { 'contact_email' => p.generic_email(r['contact_email'], 'kurs') }
      end
      rewrite('api_key_applications', %w[contact_name email address accepted_terms_ip]) do |r|
        { 'contact_name' => p.name_string(r['contact_name']),
          'email' => p.generic_email(r['email'], 'api'),
          'address' => r['address'].presence && "Musterstraße 1\n12345 Musterstadt",
          'accepted_terms_ip' => nil }
      end
      rewrite('tablet_highlight_requests', %w[email]) { |_r| { 'email' => nil } }
      # Zustimmungen zum Zweitlizenz-/Tauschantrag (#1063): Adresse der Person
      # bzw. Empfänger der letzten Anfrage; offene Links gelten nicht.
      # Namen der Sorgeberechtigten (#1087).
      rewrite('gf_license_consents', %w[email last_sent_to token_digest signer_name second_signer_name]) do |r|
        { 'email' => p.generic_email(r['email'], 'zustimmung'),
          'signer_name' => p.name_string(r['signer_name']),
          'second_signer_name' => p.name_string(r['second_signer_name']),
          'last_sent_to' => r['last_sent_to'].presence && p.generic_email(r['last_sent_to'], 'zustimmung'),
          'token_digest' => nil }
      end
      # Ereignisse der Erst-/Zweitlizenz (#1061): Begründungen der Korrektur
      # und Kennzeichnung sind Freitext, feste Schlüssel (season_end, merge …)
      # bleiben.
      rewrite('gf_license_pair_events', %w[reason reclassified_reason]) do |r|
        { 'reason' => gf_reason(r['reason']), 'reclassified_reason' => gf_reason(r['reclassified_reason']) }
      end
      rewrite('gf_license_requests', %w[data], jsonb: %w[data]) do |r|
        data = r['data']
        { 'data' => data.is_a?(Hash) && data['override_reason'].present? ? data.merge('override_reason' => PLACEHOLDER) : data }
      end
      rewrite('game_protests', %w[recipients], jsonb: %w[recipients]) do |r|
        list = r['recipients']
        { 'recipients' => if list.is_a?(Array)
                            list.map { |a| a.is_a?(String) ? p.generic_email(a, 'protest') : a }
                          else
                            list
                          end }
      end
    end

    def free_texts
      FREE_TEXTS.each do |table, columns|
        quoted = columns.map { |c| conn.quote_column_name(c) }
        sets = quoted.map { |q| "#{q} = CASE WHEN #{q} IS NULL OR #{q} = '' THEN #{q} ELSE #{conn.quote(PLACEHOLDER)} END" }
        filled = quoted.map { |q| "(#{q} IS NOT NULL AND #{q} <> '')" }.join(' OR ')
        n = conn.update("UPDATE #{conn.quote_table_name(table)} SET #{sets.join(', ')} WHERE #{filled}")
        @log.call("  #{table}: Freitexte (#{columns.join(', ')}) in #{n} Zeilen ersetzt")
      end
    end

    def purge
      PURGE.each do |table|
        n = conn.delete("DELETE FROM #{conn.quote_table_name(table)}")
        @log.call("  #{table}: #{n} Zeilen gelöscht")
      end
    end

    # --- Hilfen -----------------------------------------------------------

    # Korrekturantrag: neuer Nachname bzw. neues Geburtsdatum.
    def change_request_value(row, name_type, date_type)
      case row['correction_type']
      when name_type then { 'new_value' => p.last_name(row['new_value']) }
      when date_type
        date = p.birthdate(row['new_value'], 'change_request', row['id'])
        { 'new_value' => date&.iso8601 }
      else {}
      end
    end

    # Gründe, die der Code selbst auswertet (Player#pop_deactivation_license_entries!,
    # Entflechten), bleiben. "Sonstiges: <Freitext>" behält das Präfix, alles
    # andere Freie wird zum Platzhalter (Sperr- und Ablehnungsgründe).
    def reason(value)
      return value if value.blank? || system_reasons.include?(value)
      return 'Sonstiges: [entfernt]' if value.start_with?('Sonstiges: ')

      PLACEHOLDER
    end

    def system_reasons
      @system_reasons ||= [*Player::DEACTIVATION_REASONS, *Player::LEGACY_DEACTIVATION_REASONS, Player::MERGE_REASON]
    end

    def license_reasons(licenses)
      return licenses unless licenses.is_a?(Array)

      licenses.map do |license|
        next license unless license.is_a?(Hash)

        license = license_person_fields(license)
        next license unless license['history'].is_a?(Array)

        license.merge('history' => license['history'].map do |h|
          h.is_a?(Hash) && h['reason'].is_a?(String) ? h.merge('reason' => reason(h['reason'])) : h
        end)
      end
    end

    def gf_reason(value)
      @gf_fixed_reasons ||= (GF_FIXED_REASONS + PlayerGfRoles::TERMINAL_REASONS.values).to_set
      return value if value.blank? || @gf_fixed_reasons.include?(value)

      PLACEHOLDER
    end

    # Adresse der Erziehungsberechtigten, Begründung einer GF-Ausnahme (#1063)
    # und Begründungen im Rollenverlauf (#1061) an der Lizenz.
    def license_person_fields(license)
      out = license
      if out['gf_role_history'].is_a?(Array)
        out = out.merge('gf_role_history' => out['gf_role_history'].map do |h|
          h.is_a?(Hash) && h['reason'].is_a?(String) ? h.merge('reason' => gf_reason(h['reason'])) : h
        end)
      end
      out = out.merge('guardian_email' => p.generic_email(out['guardian_email'], 'eltern')) if out['guardian_email'].present?
      exc = out['gf_exception']
      out = out.merge('gf_exception' => exc.merge('reason' => PLACEHOLDER)) if exc.is_a?(Hash) && exc['reason'].present?
      out
    end

    # Antworten auf Zusatzfelder eines Kurses ({ feld_id => wert }). Freitext-
    # felder werden zum Platzhalter, Auswahl, Ja/Nein und Zahlen bleiben. Ein
    # Schlüssel ohne bekanntes Feld gilt als Freitext.
    def custom_answers(answers)
      return answers unless answers.is_a?(Hash)

      answers.to_h do |key, value|
        free = !CHOICE_FIELD_TYPES.include?(course_field_types[key.to_s])
        [key, free && value.is_a?(String) && value.strip.present? ? PLACEHOLDER : value]
      end
    end

    CHOICE_FIELD_TYPES = %w[select multi_select checkbox number date].freeze

    def course_field_types
      @course_field_types ||= conn.select_rows('SELECT id, field_type FROM referee_course_fields')
                                  .to_h { |id, type| [id.to_s, type] }
    end

    # Import-Warnungen tragen den unlesbaren Originalwert ('raw'), etwa ein
    # Geburtsdatum. Die Warnung bleibt, der Wert nicht.
    def without_raw(value)
      return value unless value.is_a?(Array)

      value.map { |w| w.is_a?(Hash) && w.key?('raw') ? w.merge('raw' => nil) : w }
    end

    def phone(real, id)
      real.present? ? "0000 #{id.to_s.rjust(7, '0')}" : real
    end

    # Namen in JSON-Strukturen (Spielbericht, Kursdaten) rekursiv ersetzen.
    def names_in_json(value)
      case value
      when Hash
        value.to_h do |k, v|
          if v.is_a?(String) && k.to_s.match?(LAST_NAME_KEY)
            [k, p.last_name(v)]
          elsif v.is_a?(String) && k.to_s.match?(DATE_KEY)
            [k, p.birthdate(v, value['vorname'] || value['first_name'], value['nachname'] || value['last_name'])&.iso8601]
          elsif v.is_a?(String) && k.to_s.match?(NAME_STRING_KEY)
            [k, p.name_string(v)]
          else
            [k, names_in_json(v)]
          end
        end
      when Array then value.map { |v| names_in_json(v) }
      else value
      end
    end

    # Liest `table` in Blöcken nach id und schreibt zurück, was der Block
    # ändert. Der Block bekommt die Zeile (JSONB-Spalten bereits geparst) und
    # liefert { spalte => neuer_wert }; unveränderte Werte werden übergangen.
    def rewrite(table, columns, jsonb: [])
      select = (['id'] + columns).uniq.map { |c| conn.quote_column_name(c) }.join(', ')
      quoted_table = conn.quote_table_name(table)
      last_id = 0
      changed = 0

      loop do
        rows = conn.select_all(
          "SELECT #{select} FROM #{quoted_table} WHERE id > #{last_id.to_i} ORDER BY id LIMIT #{BATCH}"
        ).to_a
        break if rows.empty?

        conn.transaction do
          rows.each do |row|
            jsonb.each { |c| row[c] = JSON.parse(row[c]) if row[c].is_a?(String) }
            original = row.transform_values { |v| v.is_a?(String) ? v.dup : Marshal.load(Marshal.dump(v)) }
            updates = yield(row).reject { |c, v| comparable(v) == comparable(original[c]) }
            next if updates.empty?

            sets = updates.map do |c, v|
              value = jsonb.include?(c) ? "#{conn.quote(v.to_json)}::jsonb" : conn.quote(v)
              "#{conn.quote_column_name(c)} = #{value}"
            end
            conn.update("UPDATE #{quoted_table} SET #{sets.join(', ')} WHERE id = #{row['id'].to_i}")
            changed += 1
          end
        end
        last_id = rows.last['id'].to_i
      end

      @log.call("  #{table}: #{changed} Zeilen geändert")
    end

    def comparable(value)
      value.respond_to?(:iso8601) ? value.iso8601 : value
    end

    # --- Selbstprüfung ----------------------------------------------------
    #
    # Vor dem Lauf wird eine Zufallsstichprobe gezogen, danach wird für jede
    # Zeile nachgerechnet: Der Pseudonymisierer ist innerhalb eines Laufs
    # deterministisch, also muss genau sein Ergebnis in der DB stehen. Jede
    # Abweichung bricht ab. Zusätzlich darf kaum ein Nachname gleich geblieben
    # sein (fängt einen Pseudonymisierer, der nichts tut).

    SAMPLE_SIZE = 500
    # Ein Ersatzname kann zufällig dem echten gleichen ("Lindner" -> "Lindner").
    MAX_UNCHANGED_SHARE = 0.05

    SAMPLES = {
      'players' => %w[first_name last_name birthdate email],
      'referees' => %w[vorname nachname geburtsdatum email],
      'referee_course_registrations' => %w[vorname nachname geburtsdatum email],
      'games' => %w[players]
    }.freeze

    def take_sample
      SAMPLES.to_h do |table, columns|
        rows = conn.select_all(
          "SELECT id, #{columns.join(', ')} FROM #{conn.quote_table_name(table)} ORDER BY random() LIMIT #{SAMPLE_SIZE}"
        ).to_a
        [table, rows]
      end
    end

    def verify!(sample)
      failures = []

      sample.each do |table, rows|
        next if rows.empty?

        now = conn.select_all(
          "SELECT id, #{SAMPLES[table].join(', ')} FROM #{conn.quote_table_name(table)} " \
          "WHERE id IN (#{rows.map { |r| r['id'].to_i }.join(',')})"
        ).to_a.index_by { |r| r['id'] }

        names = 0
        unchanged = 0
        wrong = rows.sum do |before|
          after = now[before['id']]
          next 0 unless after

          pairs = expected_pairs(table, before, after)
          name_pairs = pairs.select { |pair| pair[2] == :name && pair[3].present? }
          names += name_pairs.size
          unchanged += name_pairs.count { |_exp, act, _kind, orig| act == orig }
          pairs.count { |exp, act, _kind, _orig| comparable(exp) != comparable(act) }
        end

        @log.call("  Prüfung #{table}: #{rows.size} Zeilen, #{wrong} Abweichungen, #{unchanged}/#{names} Nachnamen gleich geblieben")
        failures << "#{table}: #{wrong} Werte nicht wie erwartet ersetzt" if wrong.positive?
        if names.positive? && unchanged.fdiv(names) > MAX_UNCHANGED_SHARE
          failures << "#{table}: #{unchanged} von #{names} Nachnamen unverändert"
        end
      end

      leftovers = PURGE.reject { |t| conn.select_value("SELECT COUNT(*) FROM #{conn.quote_table_name(t)}").to_i.zero? }
      failures << "nicht leer: #{leftovers.join(', ')}" if leftovers.any?

      raise "Pseudonymisierung unvollständig: #{failures.join('; ')}" if failures.any?
    end

    # [[erwartet, tatsächlich, art, original], ...] für eine Stichprobenzeile.
    def expected_pairs(table, before, after)
      if table == 'games'
        old_entries = lineup_entries(before['players'])
        new_entries = lineup_entries(after['players'])
        return old_entries.zip(new_entries).map { |o, n| [p.last_name(o), n, :name, o] }
      end

      first, last, date = SAMPLES[table].first(3)
      fake = p.last_name(before[last])
      [[fake, after[last], :name, before[last]],
       [p.birthdate(before[date], before[first], before[last]), after[date], :date, before[date]],
       [p.person_email(before['email'], before[first], fake), after['email'], :email, before['email']]]
    end

    def lineup_entries(json)
      data = json.is_a?(String) ? JSON.parse(json) : json
      return [] unless data.is_a?(Hash)

      %w[home guest].flat_map { |side| Array(data[side]).filter_map { |e| e['player_name'] if e.is_a?(Hash) } }
    end
  end
end
