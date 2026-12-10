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
      'api_key_applications' => %w[decision_note]
    }.freeze

    # Tabellen, die auf Staging leer sein sollen.
    PURGE = %w[versions email_logs stream_credentials].freeze

    # JSON-Schlüssel mit Nachnamen bzw. mit Namen in Freitextform.
    LAST_NAME_KEY = /\A(player_name|nachname|last_name|.+_last_name)\z/
    NAME_STRING_KEY = /\A(ausbilder|coach\d*_string)\z/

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
      rewrite('players', %w[first_name last_name birthdate email]) do |r|
        fake = p.last_name(r['last_name'])
        { 'last_name' => fake,
          'birthdate' => p.birthdate(r['birthdate'], r['first_name'], r['last_name']),
          'email' => p.person_email(r['email'], r['first_name'], fake) }
      end

      rewrite('referees', %w[vorname nachname geburtsdatum email strasse telefonnummer]) do |r|
        fake = p.last_name(r['nachname'])
        { 'nachname' => fake,
          'geburtsdatum' => p.birthdate(r['geburtsdatum'], r['vorname'], r['nachname']),
          'email' => p.person_email(r['email'], r['vorname'], fake),
          'strasse' => r['strasse'].presence && "Musterstraße #{(r['id'].to_i % 99) + 1}",
          'telefonnummer' => phone(r['telefonnummer'], r['id']) }
      end

      rewrite('referee_change_requests', %w[referee_id correction_type new_value]) do |r|
        case r['correction_type']
        when 'nachname' then { 'new_value' => p.last_name(r['new_value']) }
        when 'geburtsdatum'
          date = p.birthdate(r['new_value'], 'change_request', r['id'])
          { 'new_value' => date.respond_to?(:iso8601) ? date.iso8601 : date }
        else {}
        end
      end

      rewrite('merge_logs', %w[object_type master_id merged_id master_label merged_label]) do |r|
        { 'master_label' => r['master_label'].presence && "#{r['object_type']} #{r['master_id']}",
          'merged_label' => r['merged_label'].presence && "#{r['object_type']} #{r['merged_id']}" }
      end
    end

    def courses
      rewrite('referee_course_registrations',
              %w[vorname nachname geburtsdatum email telefon guardian_name guardian_email billing_address consent_ip]) do |r|
        fake = p.last_name(r['nachname'])
        guardian = p.full_name(r['guardian_name'])
        { 'nachname' => fake,
          'geburtsdatum' => p.birthdate(r['geburtsdatum'], r['vorname'], r['nachname']),
          'email' => p.person_email(r['email'], r['vorname'], fake),
          'telefon' => phone(r['telefon'], r['id']),
          'guardian_name' => guardian,
          'guardian_email' => p.person_email(r['guardian_email'], p.first_token(guardian),
                                             guardian.to_s.split(/\s+/).last),
          'billing_address' => r['billing_address'].presence && "Musterstraße 1\n12345 Musterstadt",
          'consent_ip' => nil }
      end

      result_columns = %w[csv master_by_importer master_final].flat_map do |set|
        prefix, suffix = result_affixes(set)
        %w[vorname nachname geburtsdatum email].map { |f| "#{prefix}#{f}#{suffix}" }
      end
      rewrite('referee_course_results', result_columns + %w[course_data], jsonb: %w[course_data]) do |r|
        changes = { 'course_data' => names_in_json(r['course_data']) }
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
        { 'contact_person' => p.full_name(r['contact_person']),
          'contact_email' => p.generic_email(r['contact_email'], 'team'),
          'feedback_contact_email' => p.generic_email(r['feedback_contact_email'], 'team') }
      end
      rewrite('referee_courses', %w[contact_email]) do |r|
        { 'contact_email' => p.generic_email(r['contact_email'], 'kurs') }
      end
      rewrite('api_key_applications', %w[contact_name email address accepted_terms_ip]) do |r|
        { 'contact_name' => p.full_name(r['contact_name']),
          'email' => p.generic_email(r['email'], 'api'),
          'address' => r['address'].presence && "Musterstraße 1\n12345 Musterstadt",
          'accepted_terms_ip' => nil }
      end
      rewrite('tablet_highlight_requests', %w[email]) { |_r| { 'email' => nil } }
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

    SAMPLE_SIZE = 500
    # Ein Ersatzname kann zufällig dem echten gleichen ("Lindner" -> "Lindner").
    MAX_UNCHANGED_SHARE = 0.05

    def take_sample
      {
        'players' => sample_rows('players', 'last_name', 'birthdate'),
        'referees' => sample_rows('referees', 'nachname', 'geburtsdatum')
      }
    end

    def sample_rows(table, name_col, date_col)
      conn.select_all(
        "SELECT id, #{name_col} AS name, #{date_col} AS date FROM #{table} " \
        "WHERE #{name_col} IS NOT NULL AND #{name_col} <> '' ORDER BY random() LIMIT #{SAMPLE_SIZE}"
      ).to_a
    end

    def verify!(sample)
      failures = []
      { 'players' => %w[last_name birthdate], 'referees' => %w[nachname geburtsdatum] }.each do |table, (name_col, date_col)|
        rows = sample[table]
        next if rows.empty?

        now = conn.select_all(
          "SELECT id, #{name_col} AS name, #{date_col} AS date FROM #{table} WHERE id IN (#{rows.map { |r| r['id'].to_i }.join(',')})"
        ).to_a.index_by { |r| r['id'] }
        same_name = rows.count { |r| now[r['id']] && now[r['id']]['name'] == r['name'] }
        same_both = rows.count { |r| now[r['id']] && now[r['id']]['name'] == r['name'] && now[r['id']]['date'] == r['date'] }
        share = same_name.fdiv(rows.size)
        @log.call("  Prüfung #{table}: #{same_name}/#{rows.size} Nachnamen unverändert, #{same_both} mit gleichem Datum")
        failures << "#{table}: #{(share * 100).round(1)} % der Stichprobe unverändert" if share > MAX_UNCHANGED_SHARE
      end

      leftovers = PURGE.reject { |t| conn.select_value("SELECT COUNT(*) FROM #{conn.quote_table_name(t)}").to_i.zero? }
      failures << "nicht leer: #{leftovers.join(', ')}" if leftovers.any?

      raise "Pseudonymisierung unvollständig: #{failures.join('; ')}" if failures.any?
    end
  end
end
