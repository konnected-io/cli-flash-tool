require_relative 'gdo_preflight'

class GdoV1sPreflight < GdoPreflight
  @product_name = 'Garage Door Opener (v1) w/ Sensor'

  def modelnum
    'GDOv1-S'
  end

  def device_type
    'GarageDoor'
  end

  def chip
    'ESP8266'
  end

  def firmware_type
    'nodemcu'
  end

  def self.download_firmware
    mainfest_url = 'https://install.konnected.io/manifests/konnected-garage-door-opener.json'
    manifest_json = JSON.parse(Net::HTTP.get(URI(mainfest_url)))
    build = manifest_json['builds'].detect{|build| build['chipFamily'] == 'ESP8266' }
    @filename = download(build['parts'][0]['path'])
  end

end