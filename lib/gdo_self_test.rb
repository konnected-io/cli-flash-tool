require_relative 'self_test_report'

# Hardware self-test for returned (or new) GDO units, mixed into a preflight
# class. Flow per unit:
#
#   1. flash the self-test firmware (erases the whole chip)
#   2. read its KTEST report over USB serial
#   3. ask the operator to confirm the LED / buzzer pattern
#   4. PASS: flash stock firmware, preregister, print the normal label
#      FAIL: log a row in the results sheet, print a failure label naming the
#            reason and the sheet row
#
# The including class describes its model's tests (class methods):
#
#   self_test_model    'GDOv2-Q' -- picks the release asset, and must match
#                      the `model=` the firmware reports
#   self_test_tests    [[sheet column, KTEST name, label reason], ...]
#   self_test_reason(result)
#                      optional: a label reason from a failed result's detail,
#                      or nil to use the table
#
# The fixtures are in konnected-esphome's garage-door-<model>-selftest.yaml.
module GdoSelfTest
  OPERATOR_QUESTION = 'Blue LED, then white LEDs, then a beep?'.freeze

  # Label-sized reasons for the tests every model's firmware runs.
  SHARED_REASONS = { 'wifi_scan' => 'WIFI RF' }.freeze

  def self.included(base)
    base.extend(ClassMethods)
  end

  module ClassMethods
    def self_test_reason(_result)
      nil
    end

    def self_test_columns
      self_test_tests.map { |column, name, _| [column, name] }
    end

    def self_test_firmware
      @self_test_filename
    end

    # `override` is an optional local .bin path (config.yaml self_test.firmware),
    # for testing a self-test build before it's released.
    def download_self_test_firmware(override = nil)
      if override.present?
        path = File.expand_path(override)
        raise "Self-test firmware not found: #{path}" unless File.exist?(path)

        # Both models' self-tests build locally, so a stale path can easily
        # name the other one. ESPHome embeds the project name in the image.
        project = "konnected.garage-door-#{self_test_model.downcase}-selftest"
        unless File.binread(path).include?(project)
          raise "#{path} is not a #{self_test_model} self-test build (no #{project} inside). " \
                "Set self_test.#{self_test_model}.firmware in config.yaml."
        end

        puts Rainbow("Self-test firmware (local): #{path}").green
        return @self_test_filename = path
      end

      asset_name = /\Akonnected-esphome-selftest-#{Regexp.escape(self_test_model)}-[\d.]+\.bin\z/
      release = JSON.parse(Net::HTTP.get(URI(GdoSelfTest::RELEASES_URL)))
      asset = release['assets'].detect { |a| a['name'].match?(asset_name) }
      unless asset
        raise "Release #{release['tag_name']} has no self-test firmware " \
              "(konnected-esphome-selftest-#{self_test_model}-*.bin). " \
              "Set self_test.#{self_test_model}.firmware in config.yaml to a local build."
      end
      @self_test_filename = download(asset['browser_download_url'])
    end

    def download(url)
      filename = url.split('/').last
      puts Rainbow("Downloading #{url}").yellow
      URI.open(url) do |file|
        File.open("#{Dir.home}/Downloads/#{filename}", 'wb') { |f| f.write(file.read) }
      end
      filename
    end
  end

  RELEASES_URL = 'https://api.github.com/repos/konnected-io/konnected-esphome/releases/latest'.freeze

  def start
    @runner.self_test? ? self_test_start : super
  end

  def self_test_start
    settings = @runner.self_test_settings
    # Covers up to 3 harness waits of 45s each (plus the GDO White's 45s range
    # box wait), boot and WiFi.
    timeout = (settings[:report_timeout] || 240).to_i
    failures = [] # [[label reason, sheet detail], ...]
    operator = nil

    status 'SELF-TEST: flashing test firmware'
    unless flash_firmware(self.class.self_test_firmware)
      return fail_unit(failures: [['FLASH FAIL', 'could not write the self-test firmware']])
    end

    status 'SELF-TEST: running'
    report = SelfTestReport.read(port, timeout: timeout) do |msg|
      if msg.match?(/waiting for harness|re-apply/)
        @runner.update_status port, Rainbow("APPLY HARNESS: #{msg}").black.bg(:yellow)
      else
        status "SELF-TEST: #{msg}"
      end
    end

    if report.nil?
      failures << ['NO TEST REPORT', "no self-test report within #{timeout}s (did it boot?)"]
    elsif report.format != SelfTestReport::FORMAT
      failures << ['TEST FW MISMATCH', "firmware report format #{report.format.inspect}, tool expects #{SelfTestReport::FORMAT}"]
    elsif report.model && report.model != self.class.self_test_model
      failures << ['TEST FW MISMATCH', "#{report.model} self-test firmware on a #{self.class.self_test_model} run"]
    else
      if report.mac && @device_id && report.mac != @device_id
        failures << ['ID MISMATCH', "flashed #{@device_id} but #{report.mac} reported"]
      end
      reasons = SHARED_REASONS.merge(self.class.self_test_tests.to_h { |_, name, reason| [name, reason] })
      report.failures.each do |r|
        reason = self.class.self_test_reason(r) || reasons.fetch(r.name, r.name.upcase)
        failures << [reason, "#{r.name}: #{r.detail}"]
      end
      wifi = check_wifi(report, settings)
      failures << wifi if wifi
    end

    # Only spend the operator's time once the automated checks have passed.
    if failures.empty?
      operator = @runner.ask_operator(port, OPERATOR_QUESTION)
      if operator.nil?
        # Pulled before anyone judged it: not a result, so no row and no label.
        @runner.update_status port, Rainbow("#{@device_id}: unplugged before the LED / buzzer check - retest").yellow
        return
      end
      failures << ['LED/BUZZER', 'operator: LED / buzzer pattern not right'] unless operator
    end

    return fail_unit(failures: failures, report: report, operator: operator) if failures.any?

    status 'SELF-TEST PASSED: flashing stock firmware'
    unless flash_firmware
      return fail_unit(failures: [['FLASH FAIL', 'could not write the stock firmware']], report: report, operator: operator)
    end

    if @runner.config.preregister && !preregister
      # A cloud problem, not a device fault: keep the record, skip the label.
      record(result: 'PASS', report: report, operator: operator, notes: 'preregister failed; re-run flash-only')
      return
    end

    record(result: 'PASS', report: report, operator: operator)
    if @runner.config.label_printer[:enabled]
      generate_label
      print_label
    end
    finish
  end

  private

  def status(message)
    @runner.update_status port, Rainbow(message).yellow
  end

  # Optional site check on top of the firmware's lenient RSSI floor: require a
  # known SSID (e.g. the office AP) at a minimum signal strength.
  def check_wifi(report, settings)
    ssid = settings[:wifi_ssid]
    return nil if ssid.blank?

    min = (settings[:min_rssi] || -70).to_i
    _, rssi = report.access_points.detect { |name, _| name == ssid }
    return ['WIFI RF', "#{ssid} not seen in scan"] unless rssi
    return ['WIFI RF', "#{ssid} at #{rssi} dBm, need >= #{min}"] if rssi < min

    nil
  end

  def fail_unit(failures:, report: nil, operator: nil)
    reason = failures.first[0]
    reason += " +#{failures.size - 1}" if failures.size > 1
    details = failures.map(&:last).join('; ')

    status "FAIL: #{reason} - recording"
    row = record(result: 'FAIL', failure: reason, details: details, report: report, operator: operator)

    if @runner.config.label_printer[:enabled] && @device_id
      generate_failure_label(reason, row)
      print_label
    end

    @runner.increment_failure
    where = row ? "row #{row}" : "NOT IN SHEET (#{@runner.results_sheet.last_error&.message&.slice(0, 60)})"
    id = @device_id || 'unknown device - label by hand'
    @runner.update_status port, Rainbow("FAIL #{id}: #{reason} - #{where}").red.inverse
    false
  end

  def record(result:, report: nil, operator: nil, failure: nil, details: nil, notes: nil)
    cell = lambda do |name|
      r = report && report[name]
      r ? "#{r.verdict} #{r.detail}".strip : ''
    end
    wifi = if report
      aps = report.access_points.first(3).map { |name, rssi| "#{name} #{rssi}" }.join(', ')
      [cell.call('wifi_scan'), aps].reject(&:blank?).join(' | ')
    end

    tests = self.class.self_test_tests.to_h { |_, name, _| [name.to_sym, cell.call(name)] }
    @runner.results_sheet.append(
      device_id: @device_id || 'unknown',
      result: result,
      failure: failure,
      details: details,
      **tests,
      wifi: wifi,
      operator: operator.nil? ? '' : (operator ? 'OK' : 'REJECTED'),
      selftest_fw: report&.fw,
      stock_fw: result == 'PASS' ? self.class.firmwares : '',
      batch: @batchnum || @runner.batchnum,
      notes: notes
    )
  end

  # Same 1" x 0.5" stock as the shipping label:
  #
  #   FAIL: BUS ECHO 9600
  #   64e833692dec      [dm]
  #   Row 142           [dm]
  #   2026-11-23
  def generate_failure_label(reason, row)
    label = Zebra::Zpl::Label.new(width: 203, length: 101, print_speed: 3)
    label << Zebra::Zpl::Text.new(
      data: "FAIL: #{reason}", position: [15, 12], font_size: Zebra::Zpl::FontSize::SIZE_2
    )
    label << Zebra::Zpl::Text.new(
      data: @device_id, position: [15, 42], font_size: Zebra::Zpl::FontSize::SIZE_1
    )
    label << Zebra::Zpl::Text.new(
      data: row ? "Row #{row}" : 'Row: not logged', position: [15, 60], font_size: Zebra::Zpl::FontSize::SIZE_1
    )
    label << Zebra::Zpl::Text.new(
      data: Time.now.strftime('%Y-%m-%d'), position: [15, 78], font_size: Zebra::Zpl::FontSize::SIZE_1
    )
    label << Zebra::Zpl::Datamatrix.new(data: @device_id, position: [150, 42], symbol_height: 3)
    @label = label
  end
end
