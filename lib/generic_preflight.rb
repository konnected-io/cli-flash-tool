require 'tempfile'
require_relative 'shell'

class GenericPreflight
  ESPTOOL = 'esptool.py'.freeze

  attr_reader :port

  class << self
    def product_name
      @product_name
    end

    # The stock firmware in a few words, for the station header.
    def firmware_summary
      @firmware_label || Array(firmwares).map { |f| File.basename(f.is_a?(Hash) ? f[:file] : f.to_s) }.join(' + ')
    end

    # Saves `url` into ~/Downloads and returns the filename.
    def download(url)
      filename = url.split('/').last
      URI.open(url) do |file|
        File.open("#{Dir.home}/Downloads/#{filename}", 'wb') { |f| f.write(file.read) }
      end
      filename
    end
  end

  # `bay` is this board's card on the station display: progress is reported to it.
  def initialize(port, runner, bay)
    @started_at = Time.now
    @runner = runner
    @port = port
    @bay = bay
  end

  # The steps this board will go through, in order, for the bay's display.
  def stages
    [
      (@runner.config.flash ? :flash : :identify),
      (:cloud if @runner.config.preregister),
      (:label if label_enabled?)
    ].compact
  end

  def label_enabled?
    @runner.config.label_printer && @runner.config.label_printer[:enabled]
  end

  # Runs esptool, yielding each line of its output worth showing. => [success?, all lines]
  def esptool(*args)
    lines = []
    ok = Shell.stream(ESPTOOL, *args) do |line|
      line = line.gsub(/\e\[[0-9;]*m/, '').strip # esptool 5 colours its output even in a pipe
      next if line.empty?
      lines << line
      yield line if block_given? && !line.start_with?('Warning:') # deprecation notices
    end
    [ok, lines]
  end

  # Erases the whole chip and writes `firmwares` (default: the product's stock
  # image). Entries are filenames in ~/Downloads, or absolute paths.
  def flash_firmware(firmwares = self.class.firmwares, stage: :flash)
    image_path = ->(file) { file.start_with?('/') ? file : "#{Dir.home}/Downloads/#{file}" }
    file_parts = if firmwares.is_a?(Array)
      firmwares.flat_map { |part| [part[:offset], image_path.call(part[:file])] }
    else
      ['0x0', image_path.call(firmwares)]
    end
    image = firmwares.is_a?(Array) ? "#{firmwares.size} images" : File.basename(firmwares)

    @bay.stage(stage, :run, 'Connecting')
    success, esptool_output = esptool("--port=#{port}", '--baud', '460800', 'write_flash', '-e', '--flash_mode', 'dio', *file_parts) do |line|
      # esptool prints the MAC before writing, so the unit is identified early.
      @bay.device_id ||= mac_from(line)
      if (percent = line[/(\d+(?:\.\d+)?)\s*%/, 1])
        @bay.stage(stage, :run, "Writing #{image}", progress: percent.to_f / 100)
      else
        @bay.stage(stage, :run, line.strip)
      end
    end

    # A failed write still identifies the unit.
    mac = esptool_output.filter_map { |line| mac_from(line) }.first
    @device_id = @bay.device_id = mac if mac

    if success && @device_id
      @bay.stage(stage, :run, 'Waiting for the board to reset')
      sleep 1 # wait for device to reset after flashing
      @bay.stage(stage, :ok, image)
      true
    else
      @bay.stage(stage, :fail, esptool_error(esptool_output) || 'Failed to flash the firmware!')
      false
    end
  end

  def get_device_id
    @bay.stage(:identify, :run, 'Reading chip ID')
    _, esptool_output = esptool("--port=#{port}", '--baud', '460800', 'chip_id') do |line|
      @bay.stage(:identify, :run, line.strip)
    end
    @device_id = @bay.device_id = esptool_output.filter_map { |line| mac_from(line) }.first
    unless @device_id
      @bay.stage(:identify, :fail, esptool_error(esptool_output) || 'No MAC address from esptool')
      return nil
    end
    @bay.stage(:identify, :ok, 'firmware left as it is')
    @device_id
  end

  def print_label
    @bay.stage(:label, :run, "Printing label: #{@device_id}")
    case @runner.config.label_printer[:type]
    when 'pdf'
      print_pdf_label
    when 'zpl'
      print_zpl_label
    else
      @bay.stage(:label, :skip, "Invalid label type `#{@runner.config.label_printer[:type]}`!")
      return
    end
    @bay.stage(:label, :ok, @runner.config.label_printer[:name])
  end

  def preregister
    @bay.stage(:cloud, :run, 'Pre-registering in Konnected Cloud')
    status_code, body = invoke_preregister(
      id: @device_id,
      batch: @runner.batchnum,
      type: device_type,
      firmware: firmware_type,
      chip: chip
    )

    unless status_code == 200
      @bay.stage(:cloud, :fail, "HTTP #{status_code} #{body}")
      return false
    end
    payload = JSON.parse(body)
    @batchnum = payload['batch']&.to_i
    @bay.stage(:cloud, :ok, "registered · batch #{@batchnum || @runner.batchnum}")
    true
  end

  def finish
    @bay.pass!
  end

  def wait_till_unplugged
    until !Ports.present?(port) do
      sleep 1
    end
  end

  private

  # => [HTTP status, response body] from the cloud's preregister job
  def invoke_preregister(payload)
    lambda_client = Aws::Lambda::Client.new(
      region: 'us-east-1', credentials: @runner.sso_credentials
    )
    resp = lambda_client.invoke({
      function_name: 'konnected-cloud-prod-v5-device_job-preregister',
      payload: payload.to_json
    })
    [resp.status_code, resp.payload.read]
  end

  def mac_from(line)
    line[/^MAC:\s+(\S+)/, 1]&.delete(':')
  end

  # The line of esptool's output that says what went wrong, if there is one.
  def esptool_error(lines)
    line = lines.detect { |l| l =~ /fatal error/i } ||
           lines.reverse.detect { |l| l !~ /\AWarning:/ && l =~ /error|failed|could not|invalid|no such file|not found/i }
    line&.delete('│')&.strip&.sub(/\AA fatal error occurred:\s*/, '')
  end

  def print_zpl_label
    print_job = Zebra::PrintJob.new @runner.config.label_printer[:name]
    ip = @runner.config.label_printer[:ip]
    print_job.print @label, ip, print_service: 'lp'
  end

  def print_pdf_label
    zpl = ''
    @label.dump_contents zpl
    png = Labelary::Label.render zpl: zpl, content_type: 'application/pdf', dpmm: 8, width: 1, height: 0.5
    file = Tempfile.new(['label', '.pdf'])
    file.write(png)
    file.close
    Shell.capture('lp', '-d', @runner.config.label_printer[:name], '-o', 'orientation-requested=4', '-o', 'media=0.5x1.1', file.path)
    file.unlink
  end

end
