require 'test_helper'

# ActiveStorage zeichnet seine Routen nicht selbst (draw_routes = false), die
# lesenden stehen in config/routes.rb. Hier festgehalten: Die Schreibwege fuer
# Direct Upload existieren nicht, und jeder Lesepfad, den die App erzeugt,
# liefert die Datei weiterhin aus.
class ActiveStorageRoutesTest < ActionDispatch::IntegrationTest
  setup do
    create(:setting)
    @prefix = ActiveStorage.routes_prefix
    @helpers = Rails.application.routes.url_helpers
  end

  test 'Direct Upload ist nicht routbar' do
    assert_raises(ActionController::RoutingError) do
      post "#{@prefix}/direct_uploads",
           params: { blob: { filename: 'x.png', byte_size: 1, checksum: 'abc', content_type: 'image/png' } },
           as: :json
    end
  end

  test 'Schreiben in den Disk-Service ist nicht routbar' do
    assert_raises(ActionController::RoutingError) do
      put "#{@prefix}/disk/irgendein-token", params: +'x', headers: { 'Content-Type' => 'image/png' }
    end
  end

  test 'rails_blob_path leitet auf den Disk-Service um, der die Datei liefert' do
    blob = ActiveStorage::Blob.create_and_upload!(io: StringIO.new('inhalt-123'), filename: 'bericht.pdf',
                                                  content_type: 'application/pdf')

    path = @helpers.rails_blob_path(blob, disposition: 'inline', only_path: true)
    assert path.start_with?("#{@prefix}/blobs/redirect/")

    get path
    assert_response :redirect
    assert_match %r{#{Regexp.escape(@prefix)}/disk/}, response.location

    follow_redirect!
    assert_response :success
    assert_equal 'inhalt-123', response.body
  end

  test 'Vereinslogo und kleine Variante sind ueber die Proxy-URLs abrufbar' do
    club = create(:club)
    club.logo.attach(io: File.open(png_path), filename: 'logo.png', content_type: 'image/png')

    get club.logo_url
    assert_response :success
    assert_equal File.binread(png_path), response.body

    get club.logo_small_url
    assert_response :success
    assert_equal 'image/png', response.media_type
  end

  test 'Representation-Redirect einer Variante liefert ueber den Disk-Service' do
    club = create(:club)
    club.logo.attach(io: File.open(png_path), filename: 'logo.png', content_type: 'image/png')

    get @helpers.rails_representation_path(club.logo.variant(resize_to_fit: [50, 50]), only_path: true)
    assert_response :redirect

    follow_redirect!
    assert_response :success
    assert_equal 'image/png', response.media_type
  end

  private

  def png_path
    @png_file ||= Tempfile.new(['logo', '.png'])
    @png_path ||= begin
      Vips::Image.black(120, 60).add(200).cast('uchar').write_to_file(@png_file.path)
      @png_file.path
    end
  end
end
