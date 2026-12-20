require 'zebra/zpl'
require 'labelary'
require 'ssdp'
require 'zeroconf'
require 'net/ping'
require_relative 'generic_preflight'

class ProPreflight < GenericPreflight

  @product_name = 'Alarm Panel Pro'

  def modelnum
    'APPROv1'
  end

  def device_type
    'AlarmPanel'
  end

  def chip
    'ESP32'
  end

  def firmware_type
    'esphome'
  end

  def self.download_firmware
    @no_mdns = false # another product on the menu (NextgenID) may have set it
    github_releases_url = 'https://api.github.com/repos/konnected-io/konnected-esphome/releases/latest'
    key = 'konnected-esphome-alarm-panel-pro-v1.8-ethernet'
    release_json = JSON.parse(Net::HTTP.get(URI(github_releases_url)))
    release = release_json['assets'].detect{|asset| asset['name'].start_with?(key) }
    @filename = download(release['browser_download_url'])
  end

  def self.nextgenid_firmware
    @no_mdns = true
    @filename = 'alarm-panel-pro-kiosk-alarm-0.4.0.bin'
  end

  def self.firmwares
    @filename
  end

  def stages
    keys = super
    keys.insert(1, :network) if @runner.config.network_check
    keys
  end

  def start
    if @runner.config.flash
      return unless flash_firmware
    else
      return unless get_device_id
      sleep 5
    end
    if @runner.config.network_check
      return unless network_check
    end
    if @runner.config.preregister
      return unless preregister
    end
    if label_enabled?
      generate_label
      print_label
    end
    finish
  end

  def erase_lfs_region
    esptool("--port=#{port}", '--baud', '115200', 'erase_region', '0x310000', '0x58000')
  end

  def network_check
    if firmware_type == 'esphome'
      if RUBY_PLATFORM.include?('linux')
        network_check_avahi
      else
        network_check_zeroconf
      end
    else
      network_check_ssdp
    end
  end

  def network_check_zeroconf
    unless self.class.instance_variable_get(:@no_mdns)
      mdns_result = nil
      begin
        Timeout.timeout(30) do |sec|
          start_time = Time.now.to_i
          countdown = sec

          until mdns_result do
            connect_ethernet_prompt(countdown)
            ZeroConf.browse('_konnected._tcp.local') do |res|
              txt = res.additional.find{|r| r[2].is_a?(Resolv::DNS::Resource::IN::TXT)}
              if txt && txt[2]&.strings&.include?("mac=#{@device_id}")
                mdns_result = res
              end
            end
            countdown = sec - (Time.now.to_i - start_time)
          end
        end
      rescue Timeout::Error
        @bay.stage(:network, :fail, 'No network connection!')
        return false
      end

      ip = mdns_result.additional[2][2].address
    else
      ip = "konnected-#{@device_id[6,12]}.local"
      pinged = false
      begin
        Timeout.timeout(30) do |sec|
          until pinged do
            @bay.stage(:network, :run, "Finding #{ip} on the network")
            pinged = Net::Ping::External.new(ip).ping?
            sleep 1 if !pinged
          end
        end
      rescue Timeout::Error
        @bay.stage(:network, :fail, 'No network connection!')
        return false
      end
    end

    ping_check(ip)
  end

  def network_check_avahi
    ip = nil
    begin
      Timeout.timeout(30) do |sec|
        start_time = Time.now.to_i
        countdown = sec

        until ip do
          connect_ethernet_prompt(countdown)
          addr = nil
          Shell.stream('avahi-browse', '-r', '-t', '_konnected._tcp') do |line|
            if line.strip.start_with?('address')
              addr = line.match(/\[([\d\.]+)\]/)[1]
            end
            if line.strip.start_with?('txt')
              if line.match(/mac=#{@device_id}/)
                ip = addr
              end
            end
          end
          countdown = sec - (Time.now.to_i - start_time)
        end
      end
    rescue Timeout::Error
      @bay.stage(:network, :fail, 'No network connection!')
      return false
    end

    ping_check(ip)
  end


  # deprecated for nodemcu firmware
  def network_check_ssdp
    ssdp_result = nil

    begin
      # connect to network
      Timeout.timeout(30) do |sec|
        start_time = Time.now.to_i
        countdown = sec
        until ssdp_result do
          connect_ethernet_prompt(countdown)
          st = 'urn:schemas-konnected-io:device:Security:2'
          res = SSDP::Consumer.new(timeout: 3).search(service: st)
          ssdp_result = res.detect do |r|
            r[:params]['ST'] == 'urn:schemas-konnected-io:device:Security:2' &&
              r[:params]['USN'].match(/\w{2}#{@device_id[0,10]}/)
          end
          countdown = sec - (Time.now.to_i - start_time)
        end
      end
    rescue Timeout::Error
      @bay.stage(:network, :fail, 'No network connection!')
      return false
    end

    ip = ssdp_result[:address]
    ping_check(ip)
  end

  def generate_label
    @bay.stage(:label, :run, "Generating label: #{@device_id}")
    label = Zebra::Zpl::Label.new(
      width:        203,
      length:       101,
      print_speed:  3,
      print_density: 15
    )
  
    label << Zebra::Zpl::Text.new(
        data:       "#{@device_id}",
        position:   [25, 20],
        font_size:  Zebra::Zpl::FontSize::SIZE_2,
      )
  
    label << Zebra::Zpl::Text.new(
        data: "Batch: #{@batchnum}",
        position: [25, 50],
        font_size: Zebra::Zpl::FontSize::SIZE_2
      )
  
    label << Zebra::Zpl::Datamatrix.new(
        data:             @device_id,
        position:         [160,20],
        symbol_height:     3
      )
  
    @label = label
  end

  private

  def connect_ethernet_prompt(countdown)
    @bay.stage(:network, :run, 'Waiting for the board to appear on the network')
    @bay.alert!("CONNECT ETHERNET NOW · #{countdown}s", key: :ethernet)
  end

  # Ping the board, once more if only a little was lost; any loss after that fails it.
  def ping_check(ip)
    @bay.stage(:network, :run, "Ethernet connected with IP #{ip} · running ping test")
    packet_loss = ping_test(ip)
    if packet_loss > 0 && packet_loss < 10
      @bay.stage(:network, :run, "RETRY: packet loss #{packet_loss}% · trying again")
      packet_loss = ping_test(ip)
    end
    if packet_loss > 0
      @bay.stage(:network, :fail, "Packet loss #{packet_loss}%")
      return false
    end
    @bay.stage(:network, :ok, "#{ip} · no packet loss")
    true
  end

  def ping_test(ip)
    if RUBY_PLATFORM.include?('linux')
      ping_on_linux(ip)
    else
      ping_on_mac(ip)
    end
  end

  def ping_on_mac(ip)
    ping, = Shell.capture('ping', ip, '-g', '56', '-G', '1500', '-h', '256', '-i', '0.5', '-q')
    packet_loss = ping.match(/(\d+\.\d+)% packet loss/)[1].to_i
    return packet_loss
  end

  def ping_on_linux(ip)
    ping, = Shell.capture('ping', ip, '-s', '1088', '-c', '6', '-W', '3', '-q')
    packet_loss = ping.match(/(\d*\.?\d+)% packet loss/)[1].to_i
    return packet_loss
  end

end
