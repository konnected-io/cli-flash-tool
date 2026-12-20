require_relative 'ui'
require_relative 'banner'
require_relative 'bay'

module Console
  # One flashing run: a product, a batch, and the bays on the bench. Watches the USB serial
  # ports, starts a job for every board that is plugged in (each on its own thread), and
  # draws the dashboard. The device classes know it as their `runner`.
  class Station
    MAX_BAYS = 9 # bays are picked with the number keys
    SOUNDS = { pass: 'Glass', fail: 'Basso', attention: 'Tink' }.freeze

    # Settings that only make sense for one model: its firmware image and its
    # results sheet (each model has its own columns).
    PER_MODEL_SELF_TEST_KEYS = %w[firmware sheet_id sheet_tab].freeze
    # The flat `self_test:` config predates per-model sections; its per-model
    # keys still apply to the blaQ.
    LEGACY_SELF_TEST_MODEL = 'GDOv2-Q'.freeze

    Unit = Struct.new(:device_id, :result, :reason, :seconds)

    attr_reader :config, :batchnum, :bays, :passed, :failed, :history, :product, :warnings
    attr_accessor :sound
    attr_writer :credentials

    def initialize(config:, product:, batchnum:, self_test: false, credentials: nil, goal: nil, sound: false, demo: false)
      @config = config
      @product = product
      @device_class = product[:klass]
      @batchnum = batchnum
      @self_test = self_test
      @credentials = credentials
      @goal = goal
      @sound = sound
      @demo = demo
      @bays = Array.new((config.bays || 4).to_i.clamp(1, MAX_BAYS)) { |i| new_bay(i + 1) }
      @lock = Monitor.new
      @pending_confirm = {}   # port => Queue, units waiting on the operator
      @confirm_mutex = Mutex.new
      @selected_slot = nil
      @passed = 0
      @failed = 0
      @history = []
      @pass_seconds = 0.0
      @warnings = []
      @started_at = Time.now
    end

    # ---------------------------------------------------------------- what the device classes use

    def self_test?
      @self_test
    end

    def sso_credentials
      @credentials
    end

    # config.yaml `self_test`, with the product's own section (keyed by model,
    # e.g. `GDOv2-S:`) merged over the shared settings.
    def self_test_settings
      settings = (config.respond_to?(:self_test) ? config.self_test : nil) || {}
      settings = settings.to_h.with_indifferent_access
      model = @device_class.respond_to?(:self_test_model) ? @device_class.self_test_model : nil
      shared = settings.reject { |key, value| value.is_a?(Hash) && key.to_s.start_with?('GDO') }
      shared = shared.except(*PER_MODEL_SELF_TEST_KEYS) unless model == LEGACY_SELF_TEST_MODEL
      shared.merge(model ? settings[model] || {} : {})
    end

    def results_sheet
      @results_sheet ||= ResultsSheet.new(
        sheet_id: self_test_settings[:sheet_id],
        tab: self_test_settings[:sheet_tab] || 'Results',
        test_columns: @device_class.self_test_columns
      )
    end

    # Blocks the calling unit's thread until the operator answers for its bay.
    # Returns true / false, or nil if the unit was unplugged before an answer.
    def ask_operator(port, question)
      bay = @bays.find { |b| b.port == port }
      queue = Queue.new
      @confirm_mutex.synchronize { @pending_confirm[port] = queue }
      bay&.ask(question)
      gone_since = nil
      loop do
        answer = queue.pop(timeout: 1)
        return answer == :yes unless answer.nil?

        # A brief USB drop is normal; a few seconds gone means it was unplugged.
        gone_since = Ports.present?(port) ? nil : (gone_since || Time.now)
        next unless gone_since && Time.now - gone_since > 5

        @confirm_mutex.synchronize { @pending_confirm.delete(port) }
        return nil
      end
    ensure
      bay&.answered
    end

    # ---------------------------------------------------------------- the run

    def start
      @started_at = Time.now
      @scanner = Thread.new do
        loop do
          begin
            scan
          rescue StandardError => e
            UI.notice("port scan: #{e.class}: #{e.message}")
          end
          sleep 1
        end
      end
    end

    # Stop everything, including boards that are mid-job.
    def stop
      @stopping = true
      @scanner&.kill
      Shell.kill_all
      @bays.each { |bay| bay.thread&.kill }
      @bays.each { |bay| bay.thread&.join(2) }
    end

    # Boards still being worked on.
    def active
      @bays.count { |bay| bay.thread&.alive? }
    end

    def seconds
      Time.now - @started_at
    end

    def scan
      @lock.synchronize do
        Ports.list(config.serial_port_pattern).each do |port|
          # A bay that still holds this port is either mid-job (a unit can drop off USB for
          # a moment: the ESP32-S3's native USB re-enumerates on every chip reset) or done
          # and waiting to be unplugged. Either way, never start a second job on it.
          next if @bays.any? { |bay| bay.port == port }

          bay = free_bay_for(port)
          bay ? launch(bay, port) : UI.notice("#{File.basename(port)}: all #{MAX_BAYS} bays are in use")
        end
        @bays.each do |bay|
          next if bay.empty? || bay.thread&.alive?
          bay.release! unless Ports.present?(bay.port)
        end
      end
    end

    # Returns :leave when the operator is done with this run.
    def handle_key(key)
      if @leaving
        @leaving = false
        return key.to_s.downcase == 'y' ? :leave : nil
      end
      case key.is_a?(String) ? key.downcase : key
      when /\A[1-9]\z/
        slot = key.to_i
        @selected_slot = slot == @selected_slot || slot > @bays.size ? nil : slot
      when 'y', 'n'
        answer(key.downcase == 'y' ? :yes : :no)
      when 'r'
        retry_bay
      when :esc
        return request_leave
      end
      nil
    end

    # ESC or Ctrl-C. Leaves at once when the bench is idle; otherwise asks first.
    def request_leave
      return :leave if active.zero? || @leaving
      @leaving = true
      nil
    end

    def summary
      { product: @product[:label], self_test: @self_test, passed: @passed, failed: @failed, seconds: seconds }
    end

    # ---------------------------------------------------------------- display

    def lines(w, h)
      foot = footer(w)
      bays = @bays.dup
      room = h - foot.size
      slim = room < 4 + bays.size * 4
      compact = room < 1 + bays.size * 4
      out = header(w, slim: slim)
      confirm_bay = confirm_target
      retry_target_bay = retry_target
      bays.each do |bay|
        selected = @selected_slot == bay.slot
        answerable = bay.question ? confirm_bay.equal?(bay) : retry_target_bay.equal?(bay)
        out.concat(bay.lines(w, selected: selected, answerable: answerable, compact: compact))
      end
      out.concat(foot)
    end

    private

    def new_bay(slot)
      bay = Bay.new(slot)
      bay.on_attention = -> { cue(:attention) }
      bay
    end

    # Where a newly seen port goes. A hub port that keeps its name gets its old bay back, so
    # bays line up with the bench; otherwise an unused bay, then the one emptied most
    # recently (the operator usually swaps a board in the same spot).
    def free_bay_for(port)
      empty = @bays.select(&:empty?)
      bay = empty.find { |b| b.last_port == port } ||
            empty.find { |b| b.last_port.nil? } ||
            empty.max_by { |b| b.released_at.to_f }
      return bay if bay
      return nil if @bays.size >= MAX_BAYS

      (@bays << new_bay(@bays.size + 1)).last
    end

    def launch(bay, port)
      device = @device_class.new(port, self, bay)
      bay.load(port, device.stages)
      bay.thread = Thread.new do
        error = nil
        begin
          device.start
        rescue StandardError, ScriptError => e
          error = e
        end
        settle(bay, error) unless @stopping
      end
    end

    # A board's job is over: record how it went.
    def settle(bay, error)
      bay.finalize!(error)
      @lock.synchronize do
        case bay.result
        when :pass
          @passed += 1
          @pass_seconds += bay.seconds
        when :fail
          @failed += 1
        end
        @history << Unit.new(bay.device_id, bay.result, bay.reason, bay.seconds)
        @history.shift while @history.size > 50
      end
      cue(bay.result == :pass ? :pass : :fail)
    end

    # The bay Y / N applies to: the only one waiting, or the one picked by number.
    def confirm_target
      waiting = @bays.select(&:question)
      waiting.size == 1 ? waiting.first : waiting.find { |bay| bay.slot == @selected_slot }
    end

    def answer(reply)
      @confirm_mutex.synchronize do
        port = if @pending_confirm.size == 1
          @pending_confirm.keys.first
        elsif @selected_slot
          @pending_confirm.keys.detect { |p| @bays.find { |bay| bay.port == p }&.slot == @selected_slot }
        end
        return unless port

        @pending_confirm.delete(port).push(reply)
        @selected_slot = nil
      end
    end

    # The bay R applies to: the only failed board still plugged in, or the one picked by number.
    def retry_target
      failed = @bays.select { |bay| bay.retryable? && !bay.thread&.alive? }
      failed.size == 1 ? failed.first : failed.find { |bay| bay.slot == @selected_slot }
    end

    def retry_bay
      @lock.synchronize do
        bay = retry_target
        return unless bay && Ports.present?(bay.port)

        @failed -= 1 if bay.result == :fail # it gets a second verdict
        @selected_slot = nil
        launch(bay, bay.port)
      end
    end

    def cue(kind)
      return unless @sound
      path = "/System/Library/Sounds/#{SOUNDS[kind]}.aiff"
      Process.detach(spawn('afplay', path, in: File::NULL, out: File::NULL, err: File::NULL)) if File.exist?(path)
    rescue StandardError
      nil
    end

    def header(w, slim:)
      mode = if @self_test
        UI.paint(' SELF-TEST + FLASH ', :black, :bold, bg: :amber)
      else
        UI.paint(' FLASH + PREP ', :black, :bold, bg: :blue)
      end
      mode = "#{UI.paint('DEMO', :amber, :bold)} #{mode}" if @demo
      firmware = [(@device_class.self_test_firmware_summary if @self_test), @device_class.firmware_summary].compact
                   .map { |name| name.sub('konnected-esphome-', '').sub(/(\.factory)?\.bin\z/, '') }.join(' → ')
      status = "#{UI.paint("BATCH #{@batchnum}", :ice, :bold)} #{UI.paint('·', :faint)} #{UI.paint(Time.now.strftime('%H:%M:%S'), :sky)}"
      Banner.lines(w, title: @product[:label].upcase, subtitle: slim ? nil : firmware, right_top: mode, right_bottom: status, slim: slim)
    end

    def footer(w)
      out = ['', session_line(w), recent_line(w)]
      @warnings.each { |text| out << " #{UI.paint("▲ #{text}", :amber)}" }
      notice = UI.current_notice
      out << " #{UI.paint("› #{notice}", :dim)}" if notice
      out << keys_line(w)
    end

    def session_line(w)
      elapsed = seconds
      dot = UI.paint(' · ', :faint)
      parts = []
      if @goal
        parts << "#{UI.bar(@passed / @goal.to_f, [w / 5, 10].max, :green)} #{UI.paint("#{@passed}/#{@goal}", :ice, :bold)}"
        parts << UI.paint(' GOAL REACHED ', :black, :bold, bg: :green) if @passed >= @goal
      end
      parts << UI.paint("✔ #{@passed} ready", :green, :bold)
      parts << UI.paint("✖ #{@failed} failed", :red, :bold) if @failed > 0
      parts << UI.paint(UI.clock(elapsed), :dim)
      if @passed > 0
        parts << UI.paint("#{(@passed * 3600 / elapsed).round}/hr", :sky) if elapsed > 60
        parts << UI.paint("avg #{UI.clock(@pass_seconds / @passed)} a board", :dim)
        if @goal && @passed < @goal && elapsed > 60
          parts << UI.paint("about #{UI.clock((@goal - @passed) * elapsed / @passed)} to go", :dim)
        end
      end
      " #{UI.paint('SESSION', :sky, :bold)}  #{parts.join(dot)}"
    end

    def recent_line(w)
      label = " #{UI.paint('RECENT ', :sky, :bold)}  "
      return label + UI.paint('nothing finished yet', :faint) if @history.empty?
      units = @history.last(12).reverse.map do |u|
        glyph = { pass: UI.paint('✔', :green), fail: UI.paint('✖', :red) }[u.result] || UI.paint('▲', :amber)
        "#{glyph} #{UI.paint((u.device_id ? u.device_id[-6..] : 'no ID'), u.result == :pass ? :dim : :red)}"
      end
      UI.clip(label + units.join('  '), w)
    end

    def keys_line(w)
      if @leaving
        n = active
        return " #{UI.paint(" #{n} board#{'s' unless n == 1} still in progress ", :black, :bold, bg: :amber)}  " \
               "#{UI.key_hint('Y', 'stop them and leave')}  #{UI.key_hint('any key', 'stay')}"
      end
      waiting = @bays.count(&:question)
      failed = @bays.count { |bay| bay.retryable? && !bay.thread&.alive? }
      hints = []
      hints << UI.key_hint("1-#{@bays.size}", 'pick a bay') if waiting > 1 || failed > 1
      hints << "#{UI.key_hint('Y', 'pass')}  #{UI.key_hint('N', 'fail')}" if waiting > 0
      hints << UI.key_hint('R', 'retry') if failed > 0
      hints << UI.key_hint('ESC', 'menu')
      " #{hints.join('  ')}"
    end
  end
end
