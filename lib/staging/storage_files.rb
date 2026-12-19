require 'stringio'

module Staging
  # Dateien (ActiveStorage) für den Staging-Klon.
  #
  # Kopiert werden nur Logos, Banner und Dokumentvorlagen: Sie zeigen nichts
  # Persönliches, und ohne sie ist die öffentliche Ansicht voller Lücken. Alle
  # anderen Dateien (Lizenzdokumente wie Atteste und Einverständnisse,
  # Spielberichts-Scans, Protestunterlagen, Schiri-Berichte, Kurs-CSVs)
  # bekommen eine kleine Platzhalterdatei. Anzahl, Zuordnung und Prüfstatus
  # der Dokumente bleiben so wie auf Prod, der Inhalt nicht.
  #
  # Ablauf im Refresh-Skript (saisonmanager-docker):
  #   1. rake staging:storage_keep_list  -> Pfade der zu kopierenden Dateien
  #   2. nur diese Pfade per tar von Prod nach Staging
  #   3. rake staging:storage_placeholders -> Platzhalter für den Rest
  class StorageFiles
    KEEP = {
      'Club' => %w[logo],
      'Team' => %w[logo],
      'League' => %w[logo banner],
      'GameOperation' => %w[banner],
      'StateAssociation' => %w[logo banner],
      'DocumentType' => %w[template]
    }.freeze

    # 1 x 1 Pixel, grau.
    PNG = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII='
          .unpack1('m0').freeze
    TEXT = "Platzhalter (Staging)\n".freeze

    # Blobs, die echt bleiben: die KEEP-Anhänge und deren Varianten
    # (verkleinerte Logos haben einen eigenen Blob an der VariantRecord).
    def keep_blob_ids
      @keep_blob_ids ||= begin
        ids = KEEP.flat_map do |type, names|
          ActiveStorage::Attachment.where(record_type: type, name: names).pluck(:blob_id)
        end
        variants = ActiveStorage::Attachment
                   .where(record_type: 'ActiveStorage::VariantRecord',
                          record_id: ActiveStorage::VariantRecord.where(blob_id: ids).select(:id))
                   .pluck(:blob_id)
        (ids + variants).uniq
      end
    end

    # Pfade relativ zum Storage-Verzeichnis, wie der Disk-Service sie anlegt.
    def keep_paths
      ActiveStorage::Blob.where(id: keep_blob_ids).pluck(:key).map { |key| "#{key[0, 2]}/#{key[2, 2]}/#{key}" }
    end

    # Schreibt für jeden übrigen Blob eine Platzhalterdatei und passt Größe,
    # Prüfsumme und Dateinamen an (der echte Name enthält oft den Spielernamen).
    def write_placeholders!
      count = 0
      ActiveStorage::Blob.where.not(id: keep_blob_ids).find_each do |blob|
        data = self.class.placeholder_for(blob.content_type)
        blob.service.upload(blob.key, StringIO.new(data))
        blob.update_columns(
          byte_size: data.bytesize,
          checksum: blob.send(:compute_checksum_in_chunks, StringIO.new(data)),
          filename: "platzhalter-#{blob.id}#{blob.filename.extension_with_delimiter}"
        )
        count += 1
      end
      count
    end

    def self.placeholder_for(content_type)
      case content_type.to_s
      when 'application/pdf' then pdf
      when %r{\Aimage/} then PNG
      else TEXT
      end
    end

    # Kleinstes gültiges PDF mit einer Zeile Text (rund 600 Byte), damit
    # Vorschau und Download im Browser keinen Fehler zeigen.
    def self.pdf
      @pdf ||= begin
        text = 'BT /F1 18 Tf 72 720 Td (Platzhalter - Dokument auf Staging entfernt) Tj ET'
        objects = [
          '<< /Type /Catalog /Pages 2 0 R >>',
          '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
          '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Contents 4 0 R ' \
          '/Resources << /Font << /F1 5 0 R >> >> >>',
          "<< /Length #{text.bytesize} >>\nstream\n#{text}\nendstream",
          '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>'
        ]
        out = +"%PDF-1.4\n"
        offsets = objects.each_with_index.map do |body, i|
          offset = out.bytesize
          out << "#{i + 1} 0 obj\n#{body}\nendobj\n"
          offset
        end
        xref = out.bytesize
        out << "xref\n0 #{objects.size + 1}\n0000000000 65535 f \n"
        offsets.each { |o| out << format("%010d 00000 n \n", o) }
        out << "trailer\n<< /Size #{objects.size + 1} /Root 1 0 R >>\nstartxref\n#{xref}\n%%EOF\n"
        out.freeze
      end
    end
  end
end
