require 'socket'
require_relative 'ui'
require_relative 'banner'
require_relative 'station'

# The flash station console: a menu-driven terminal app around flashing, self-testing and
# pre-registering boards. Started by cli_flash_tool.rb.
module Console
  class App
    # What the station can prepare. `prepare` is the class method that fetches the firmware.
    PRODUCTS = [
      { id: :pro,       key: '1', klass: ProPreflight,    label: 'Alarm Panel Pro',                 hint: 'APPROv1 · ESP32' },
      { id: :gdov1s,    key: '2', klass: GdoV1sPreflight, label: 'Garage Door Opener (v1-S)',       hint: 'GDOv1-S · ESP8266' },
      { id: :gdov2s,    key: '3', klass: GdoV2sPreflight, label: 'Garage Door Opener White (v2-S)', hint: 'GDOv2-S · ESP32', self_test_key: 'W' },
      { id: :gdov2q,    key: '4', klass: GdoV2qPreflight, label: 'Garage Door Opener blaQ (v2-Q)',  hint: 'GDOv2-Q · ESP32', self_test_key: 'Q' },
      { id: :ap,        key: '5', klass: ApPreflight,     label: '6-zone Alarm Panel',              hint: 'APv2 · ESP8266' },
      { id: :nextgenid, key: '6', klass: ProPreflight,    label: 'NextgenID custom Pro firmware',   hint: 'kiosk-alarm · from ~/Downloads',
        prepare: :nextgenid_firmware }
    ].freeze

    LABEL_TYPES = %w[pdf zpl].freeze

    Check = Struct.new(:name, :state, :detail) # state: :pending, :ok, :fail, :off
    Step = Struct.new(:text, :state, :detail)

    def initialize(demo: false)
      @demo = demo
      @config = Config.new
      @batchnum = default_batch
      @goal = nil
      @sound = @config.sound == true
      @checks = []
      @runs = []
      @sign_in_lock = Mutex.new
    end

    def run
      UI.start!
      UI.screen = method(:home_screen)
      run_checks
      loop do
        choice = main_menu
        case choice
        when :batch then set_batch
        when :goal then set_goal
        when :sound then @sound = !@sound
        when :checks then run_checks
        when :exit then break
        when Array then run_station(*choice)
        end
      rescue Interrupt
        break
      end
    rescue Interrupt
      nil
    ensure
      UI.stop!
      sign_off
    end

    private

    # ------------------------------------------------------------------ home screen

    def home_screen(w, h)
      date = Time.now.strftime('%a %d %b %Y').upcase
      demo = @demo ? UI.paint(' DEMO MODE ', :black, :bold, bg: :amber) : nil
      lines = Banner.lines(w, title: 'FLASH STATION', subtitle: "DEVICE PREP · #{date}", slim: h < 10,
                              right_top: demo, right_bottom: UI.paint(Socket.gethostname.sub(/\..*/, ''), :dim))
      lines << "  #{UI.paint('simulated boards · nothing is flashed, registered or printed', :amber)}" if @demo
      @checks.each { |check| lines << check_line(check) }
      lines << info_line('PIPELINE', pipeline_text)
      lines << info_line('BENCH', bench_text)
      if (last = @runs.last)
        lines << info_line('LAST RUN', run_text(last))
      end
      notice = UI.current_notice
      lines << "  #{UI.paint("▲ #{notice}", :amber)}" if notice
      lines
    end

    def check_line(check)
      status = case check.state
               when :ok then UI.paint('OK  ', :green, :bold)
               when :fail then UI.paint('FAIL', :red, :bold)
               when :off then UI.paint('OFF ', :amber, :bold)
               else "#{UI.spinner}   "
               end
      color = { fail: :red, off: :amber }[check.state] || :dim
      "  #{UI.paint(check.name, :sky, :bold)} #{UI.paint('·' * (12 - check.name.size), :faint)} #{status} #{UI.paint(check.detail, color)}"
    end

    def info_line(name, text)
      "  #{UI.paint(name, :sky, :bold)} #{UI.paint('·' * (12 - name.size), :faint)} #{text}"
    end

    # What config.yaml has every board go through.
    def pipeline_text
      steps = [
        ['FLASH', @config.flash], ['NETWORK CHECK (Pro)', @config.network_check],
        ['CLOUD REGISTER', @config.preregister], ['LABEL', label_printer[:enabled]]
      ]
      steps.map { |name, on| on ? UI.paint(name, :ice) : UI.paint("#{name} off", :amber) }.join(UI.paint(' → ', :faint))
    end

    def bench_text
      if @bench_at.nil? || Time.now - @bench_at > 1
        @bench_at = Time.now
        @bench_count = Ports.list(@config.serial_port_pattern).size
      end
      count = @bench_count.zero? ? UI.paint('no boards connected', :dim) : UI.paint("#{@bench_count} board#{'s' unless @bench_count == 1} connected", :green, :bold)
      "#{count}  #{UI.paint(@config.serial_port_pattern, :faint)}"
    end

    def run_text(run)
      dot = UI.paint(' · ', :faint)
      [
        UI.paint("#{run[:product]}#{' self-test' if run[:self_test]}", :ice),
        UI.paint("✔ #{run[:passed]} ready", :green, :bold),
        (UI.paint("✖ #{run[:failed]} failed", :red, :bold) if run[:failed] > 0),
        UI.paint(UI.clock(run[:seconds]), :dim)
      ].compact.join(dot)
    end

    def main_menu
      options = [{ section: 'FLASH + PREP' }]
      PRODUCTS.each { |p| options << { key: p[:key], id: p[:id], label: p[:label], hint: p[:hint] } }
      options << { section: '' } << { section: 'SELF-TEST + FLASH' }
      PRODUCTS.select { |p| p[:self_test_key] }.each do |p|
        options << { key: p[:self_test_key], id: :"#{p[:id]}_self_test", label: p[:label], hint: 'returned units · on the test fixture' }
      end
      options << { section: '' } << { section: 'STATION' }
      options << { key: 'B', id: :batch, label: 'Batch number', hint: UI.paint(@batchnum, :ice, :bold) + UI.paint(@batchnum == default_batch ? ' · this month' : ' · custom', :dim) }
      options << { key: 'G', id: :goal, label: 'Run goal', hint: @goal ? UI.paint("#{@goal} boards", :ice, :bold) : 'no target' }
      options << { key: 'S', id: :sound, label: 'Sound cues', hint: @sound ? UI.paint('ON', :green, :bold) : 'off' }
      options << { key: 'C', id: :checks, label: 'Re-run station checks', hint: 'tools · cloud sign-in · printer' }
      options << { key: 'X', id: :exit, label: 'Exit' }

      right = -> { "#{UI.paint("BATCH #{@batchnum}", :green, :bold)} #{UI.paint('·', :faint)} #{UI.paint(Time.now.strftime('%H:%M:%S'), :sky)}" }
      title = @demo ? "MAIN MENU #{UI.paint('· DEMO', :amber, :bold)}" : 'MAIN MENU'
      choice = UI.menu(title, options, default: @last_choice, right: right, footer: '↑↓ move · ⏎ select · or press a key to start')
      product = PRODUCTS.find { |p| choice.to_s.delete_suffix('_self_test') == p[:id].to_s }
      return choice unless product

      @last_choice = choice
      [product, choice.to_s.end_with?('_self_test')]
    end

    # ------------------------------------------------------------------ station settings

    def default_batch
      Time.now.strftime('%y%m')
    end

    def set_batch
      entry = UI.ask('Batch number', hint: "4-digit YYMM · blank for this month (#{default_batch}) · ESC to cancel")
      return if entry.nil?
      if entry.empty?
        @batchnum = default_batch
      elsif entry.match?(/\A\d{4}\z/)
        @batchnum = entry
      else
        UI.notice("Batch number should be a 4-digit YYMM: kept #{@batchnum}")
      end
    end

    def set_goal
      entry = UI.ask('How many boards in this run?', hint: 'shows progress and time to go on the dashboard · blank for no target · ESC to cancel')
      return if entry.nil?
      if entry.empty? || entry == '0'
        @goal = nil
      elsif entry.match?(/\A\d{1,5}\z/)
        @goal = entry.to_i
      else
        UI.notice('Run goal should be a number of boards')
      end
    end

    # ------------------------------------------------------------------ station checks

    def run_checks
      return if @check_thread&.alive?
      @checks = [Check.new('ESPTOOL', :pending, ''), Check.new('CLOUD', :pending, ''), Check.new('LABELS', :pending, '')]
      checks = @checks
      @check_thread = Thread.new do
        %i[check_esptool check_cloud check_labels].each_with_index do |name, i|
          checks[i].state, checks[i].detail = send(name, ->(text) { checks[i].detail = text })
        rescue StandardError => e
          checks[i].state, checks[i].detail = :fail, "#{e.class}: #{e.message}"
        end
      end
    end

    def check_esptool(_say)
      out, ok = Shell.capture(GenericPreflight::ESPTOOL, 'version')
      ok ? [:ok, "esptool #{out.lines.last.to_s.strip}"] : [:fail, "#{GenericPreflight::ESPTOOL} failed: #{out.lines.last.to_s.strip}"]
    rescue Errno::ENOENT
      [:fail, "#{GenericPreflight::ESPTOOL} not found: brew install esptool"]
    end

    def check_cloud(say)
      return [:off, 'preregister is off in config.yaml: boards are not registered'] unless @config.preregister
      sign_in(say)
      [:ok, 'Konnected Cloud · signed in with AWS SSO']
    end

    def check_labels(_say)
      printer = label_printer
      return [:off, 'label printing is off in config.yaml'] unless printer[:enabled]
      return [:fail, "label_printer.type `#{printer[:type]}` in config.yaml should be pdf or zpl"] unless LABEL_TYPES.include?(printer[:type])
      out, ok = Shell.capture('lpstat', '-p', printer[:name].to_s)
      return [:fail, "#{printer[:name]}: not installed on this computer"] unless ok
      return [:fail, "#{printer[:name]}: disabled or paused"] if out =~ /disabled|paused/i
      [:ok, "#{printer[:name]} · #{printer[:type]}"]
    end

    def label_printer
      @config.label_printer || {}
    end

    # Credentials for the cloud's preregister job. Opens the AWS SSO sign-in in the browser
    # when the session has expired. `say` receives progress text.
    def sign_in(say = ->(_) {})
      @sign_in_lock.synchronize do
        @credentials = begin
          new_sso_credentials
        rescue Aws::Errors::InvalidSSOToken
          say.call('AWS SSO session expired: finish signing in in the browser')
          Shell.stream('aws', 'sso', 'login', '--sso-session', 'my-sso') { |line| say.call(line.strip) }
          new_sso_credentials
        end
      end
    end

    def new_sso_credentials
      Aws::SSOCredentials.new(
        sso_account_id: '684083964462',
        sso_role_name: 'Flasher',
        sso_region: "us-east-1",
        sso_session: 'my-sso'
      )
    end

    # ------------------------------------------------------------------ a run

    def run_station(product, self_test)
      klass = product[:klass]
      station = Station.new(config: @config, product: product, batchnum: @batchnum, self_test: self_test,
                            goal: @goal, sound: @sound, demo: @demo)
      @prep_title = "#{product[:label]}#{' · self-test + flash' if self_test}"
      @steps = []
      UI.screen = method(:prep_screen)

      ready = true
      ready &&= step('Signing in to Konnected Cloud') { |say| station_credentials(station, say) } if @config.preregister
      ready &&= step('Fetching the stock firmware') do
        klass.send(product[:prepare] || :download_firmware)
        missing = missing_firmware(klass.firmwares)
        raise "not in ~/Downloads: #{missing.join(', ')}" if missing.any?
        klass.firmware_summary
      end
      if self_test
        ready &&= step('Fetching the self-test firmware') do
          klass.download_self_test_firmware(station.self_test_settings[:firmware])
          klass.self_test_firmware_summary
        end
        if station.self_test_settings[:sheet_id].blank?
          station.warnings << "self_test.#{klass.self_test_model}.sheet_id is not set in config.yaml: results go to the local log only"
        end
      end
      unless ready
        UI.pause
        return
      end

      station.start
      started = true
      UI.screen = station.method(:lines)
      loop do
        key = UI.read_key(0.25)
        break if key && station.handle_key(key) == :leave
      rescue Interrupt
        break if station.request_leave == :leave
      end
    ensure
      station&.stop
      @runs << station.summary if started
      UI.screen = method(:home_screen)
    end

    def station_credentials(station, say)
      station.credentials = sign_in(say)
      'AWS SSO'
    end

    # Firmware images that aren't where esptool will look for them.
    def missing_firmware(firmwares)
      files = Array(firmwares).map { |f| f.is_a?(Hash) ? f[:file] : f.to_s }
      files.reject { |file| File.exist?(file.start_with?('/') ? file : "#{Dir.home}/Downloads/#{file}") }
    end

    # One line of the "getting ready" screen. The block's result is the detail shown when it
    # succeeds; an error fails the step. Returns true if it went well.
    def step(text)
      entry = Step.new(text, :run, nil)
      @steps << entry
      entry.detail = yield ->(detail) { entry.detail = detail }
      entry.state = :ok
      true
    rescue StandardError => e
      entry.state = :fail
      entry.detail = "#{e.class}: #{e.message}"
      false
    end

    def prep_screen(w, _h)
      lines = Banner.lines(w, title: 'FLASH STATION', subtitle: "GETTING READY · #{@prep_title.upcase}",
                              right_bottom: UI.paint("BATCH #{@batchnum}", :ice, :bold))
      lines << ''
      @steps.each do |s|
        glyph = { ok: UI.paint('✔', :green), fail: UI.paint('✖', :red) }[s.state] || UI.spinner
        lines << "  #{glyph} #{UI.paint(s.text, s.state == :fail ? :red : :ice)}  #{UI.paint(s.detail.to_s, s.state == :fail ? :red : :dim)}"
      end
      lines
    end

    # ------------------------------------------------------------------ exit

    # The session's runs, left in the terminal after the console closes.
    def sign_off
      puts "\n  #{UI.paint('■', :blue)} #{UI.paint('FLASH STATION OFFLINE', :dim)}"
      @runs.each { |run| puts "    #{run_text(run)}" }
      puts
    end
  end
end
