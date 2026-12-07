require_relative 'gdo_preflight'
require_relative 'gdo_self_test'

class GdoV2qPreflight < GdoPreflight
  include GdoSelfTest

  @product_name = 'Garage Door Opener blaQ'

  # The published ESP Web Tools manifest is the source of truth for the current
  # customer firmware: it names exactly one factory image, so there is no risk
  # of picking the .ota.bin (or another asset) that sits beside it in a release.
  MANIFEST_URL = 'https://install.konnected.io/manifests/esphome-gdov2-q.json'.freeze

  # Fixture: 12V into the barrel jack, plus a pull-up from that 12V to the
  # Security+ data terminal (and ground to ground) -- no garage door opener.
  def self.self_test_model
    'GDOv2-Q'
  end

  # [sheet column, KTEST name, label reason]
  def self.self_test_tests
    [
      ['Bus idle',      'bus_idle',      'BUS STUCK'],
      ['Echo 1200 8E1', 'echo_1200_8e1', 'BUS ECHO 1200'],
      ['Echo 9600 8N1', 'echo_9600_8n1', 'BUS ECHO 9600'],
    ]
  end

  # A dead-low line also means the fixture isn't making contact; say so rather
  # than implying a stuck transistor.
  def self.self_test_reason(result)
    return unless result.name == 'bus_idle'
    return 'NO CONTACT/0V' if result.detail.include?('no harness contact')

    'BUS AT 0V' if result.detail.include?('line at 0V')
  end

  def modelnum
    'GDOv2-Q'
  end

  def device_type
    'GdoV2Q'
  end

  def chip
    'ESP32'
  end

  def firmware_type
    'esphome'
  end

  def self.download_firmware
    manifest = JSON.parse(Net::HTTP.get(URI(MANIFEST_URL)))
    download_url = manifest.dig('builds', 0, 'parts', 0, 'path')
    raise "No firmware image in #{MANIFEST_URL}" if download_url.blank?

    puts Rainbow("#{manifest['name']} #{manifest['version']}").green
    @filename = download(download_url)
  end
end
