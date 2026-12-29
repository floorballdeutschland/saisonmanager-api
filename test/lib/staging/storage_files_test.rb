require 'test_helper'
require Rails.root.join('lib/staging/storage_files').to_s

class StagingStorageFilesTest < ActiveSupport::TestCase
  setup do
    create(:setting)
    @club = create(:club)
    @club.logo.attach(io: StringIO.new('echtes-logo'), filename: 'logo.png', content_type: 'image/png')

    @doc = LicenseDocument.new(player: create(:player), document_type: 'use')
    @doc.file.attach(io: StringIO.new('%PDF-1.4 echtes Attest'), filename: 'Attest_Anna_Mueller.pdf',
                     content_type: 'application/pdf')
    @doc.save!
  end

  test 'Logos bleiben echt, Dokumente werden zu Platzhaltern mit neuem Namen' do
    files = Staging::StorageFiles.new
    count = files.write_placeholders!

    assert_equal 1, count
    assert_equal 'echtes-logo', @club.logo.blob.reload.download

    blob = @doc.file.blob.reload
    data = blob.download
    assert data.start_with?('%PDF-1.4')
    assert_includes data, 'Platzhalter'
    assert_equal data.bytesize, blob.byte_size
    assert_equal "platzhalter-#{blob.id}.pdf", blob.filename.to_s
    assert_equal 'application/pdf', blob.content_type
    assert_equal 1, @doc.player.license_documents.count
  end

  test 'die Kopierliste enthaelt nur die echten Dateien im Disk-Pfadformat' do
    key = @club.logo.blob.key

    assert_equal ["#{key[0, 2]}/#{key[2, 2]}/#{key}"], Staging::StorageFiles.new.keep_paths
  end

  test 'Platzhalter je Inhaltstyp' do
    assert Staging::StorageFiles.placeholder_for('image/jpeg').start_with?("\x89PNG".b)
    assert_includes Staging::StorageFiles.placeholder_for('text/csv'), 'Platzhalter'
    assert_includes Staging::StorageFiles.pdf, 'startxref'
  end
end
