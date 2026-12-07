require_relative 'gdo_self_test'

class GdoV2sPreflight < GdoPreflight
  include GdoSelfTest

  @product_name = 'Garage Door Opener (v2) w/ Sensor'

  # Fixture: power and USB, a box the unit sits under (range sensor reads
  # ~140mm), and a hand-held terminal block: DOOR across IN/GND, STR- to IN. See garage-door-GDOv2-S-selftest.yaml.
  def self.self_test_model
    'GDOv2-S'
  end

  # [sheet column, KTEST name, label reason]
  def self.self_test_tests
    [
      ['Range sensor',  'range_sensor',     'RANGE SENSOR'],
      ['Contact',       'terminal_contact', 'NO CONTACT'],
      ['Relay close',   'relay_close',      'RELAY DEAD'],
      ['Relay open',    'relay_open',       'RELAY STUCK'],  # or a shorted input
      ['STR on',        'str_on',           'STR DEAD'],
      ['STR off',       'str_off',          'STR STUCK ON'],
    ]
  end

  def self.self_test_reason(result)
    'RANGE NO I2C' if result.name == 'range_sensor' && result.detail.include?('not responding on I2C')
  end

  def modelnum
    'GDOv2-S'
  end

  def device_type
    'GdoV2S'
  end

  def chip
    'ESP32'
  end

  def firmware_type
    'esphome'
  end

  def self.download_firmware
    github_releases_url = 'https://api.github.com/repos/konnected-io/konnected-esphome/releases/latest'
    key = 'konnected-esphome-garage-door-GDOv2-S'
    release_json = JSON.parse(Net::HTTP.get(URI(github_releases_url)))
    release = release_json['assets'].detect{|asset| asset['name'].start_with?(key) }
    download_url = release['browser_download_url']
    @filename = download_url.split('/').last
    puts Rainbow("Downloading #{download_url}").yellow
    URI.open(download_url) do |file|
      File.open("#{Dir.home}/Downloads/#{@filename}", "wb") do |f|
        f.write(file.read)
      end
    end
  end

end
