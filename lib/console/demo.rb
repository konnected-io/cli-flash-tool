# Demo mode for the flash station console (cli_flash_tool.rb --demo).
#
# Replaces the bench and every outside system with a simulation, so the console can be
# explored, shown off or developed with no boards attached: made-up boards plug themselves
# into four USB ports, esptool and the self-test firmware are play-acted, and nothing is
# downloaded, registered in the cloud, written to the results sheet or printed.
#
# The seams it replaces: Ports (what is plugged in), GenericPreflight#esptool, the cloud
# call, the label printers, the network check, SelfTestReport.read, ResultsSheet#append, the
# firmware downloads and the station checks. Net::HTTP refuses to make requests, in case
# something isn't stubbed. When the flashing path gains a new outside call, add a stub here.
#
#   DEMO_FAST=1            shorten the simulated delays
#   DEMO_SCRIPT=ok,flash   what happens to each board in turn, repeating: ok, flash (the
#                          first flash attempt fails), test (fails the self-test), network
#                          (Pro: never shows up on ethernet). Random when not set.
module Console
  module Demo
    PORTS = %w[/dev/cu.usbserial-2110 /dev/cu.usbserial-2120 /dev/cu.usbserial-2130 /dev/cu.usbserial-2140].freeze
    FAULTS = ([nil] * 16 + %i[flash test test network]).freeze

    FIRMWARE = {
      'ProPreflight'    => 'konnected-esphome-alarm-panel-pro-v1.8-ethernet-1.4.3.bin',
      'GdoV1sPreflight' => 'konnected-garage-door-opener-esp8266-2.1.2.bin',
      'GdoV2sPreflight' => 'konnected-esphome-garage-door-GDOv2-S-1.4.3.bin',
      'GdoV2qPreflight' => 'konnected-esphome-garage-door-GDOv2-Q-1.4.3.factory.bin'
    }.freeze

    class << self
      attr_accessor :station
      attr_reader :bench

      def lag(seconds)
        sleep(ENV['DEMO_FAST'].to_s.empty? ? seconds : seconds / 8.0)
      end

      def install!
        demo = self
        @bench = Bench.new

        Ports.singleton_class.prepend(Module.new do
          define_method(:list) { |_pattern| demo.bench.present }
          define_method(:present?) { |port| demo.bench.present.include?(port) }
        end)

        Net::HTTP.prepend(Module.new do
          def request(*)
            raise 'Demo mode: network access is disabled'
          end
        end)

        Station.prepend(Module.new do
          define_method(:start) do
            demo.station = self
            super()
          end
          define_method(:stop) do
            demo.station = nil
            super()
          end
        end)

        App.prepend(AppSim)
        GenericPreflight.prepend(DeviceSim)
        ProPreflight.prepend(NetworkSim)
        SelfTestReport.singleton_class.prepend(ReportSim)
        ResultsSheet.prepend(SheetSim)
        stub_downloads
        @bench.start
      end

      def stub_downloads
        FIRMWARE.each do |name, file|
          Object.const_get(name).define_singleton_method(:download_firmware) do
            @no_mdns = false
            @filename = file
            @firmware_label = 'Konnected GDO blaQ 1.4.3' if name == 'GdoV2qPreflight'
          end
        end
        ApPreflight.define_singleton_method(:download_firmware) do
          @firmwares = [{ file: 'konnected-esp8266-3.1.4.bin', offset: '0x0' }, { file: 'konnected-filesystem-0x100000-3.1.4.img', offset: '0x100000' }]
        end
        [GdoV2sPreflight, GdoV2qPreflight].each do |klass|
          klass.define_singleton_method(:download_self_test_firmware) do |_override = nil|
            @self_test_filename = "konnected-esphome-selftest-#{self_test_model}-1.1.1.bin"
          end
        end
      end
    end

    # The made-up bench: boards appear on the ports, stay until their job is over, are
    # "unplugged" a moment later and replaced by the next one.
    class Bench
      Board = Struct.new(:mac, :fault, :attempts, :unplug_at)

      def initialize
        @rng = Random.new
        @script = ENV['DEMO_SCRIPT'].to_s.split(',').map { |f| f == 'ok' || f.empty? ? nil : f.to_sym }
        @count = 0
        @boards = {}
        @arrivals = PORTS.each_with_index.to_h { |port, i| [port, Time.now + [0.5, 1.5, 4, 7][i]] }
        @lock = Mutex.new
      end

      def present
        @lock.synchronize { @boards.keys.sort }
      end

      def board(port)
        @lock.synchronize { @boards[port] }
      end

      def start
        Thread.new do
          loop do
            sleep 0.2
            tick
          end
        end
      end

      private

      def tick
        station = Demo.station
        @lock.synchronize do
          @arrivals.each do |port, at|
            next if @boards[port] || Time.now < at
            @boards[port] = Board.new(format('%012x', 0x64e833000000 + @rng.rand(0xffffff)), next_fault, 0, nil)
          end
          next unless station

          @boards.each do |port, board|
            bay = station.bays.find { |b| b.port == port }
            if bay.nil? || bay.working?
              board.unplug_at = nil
              next
            end
            # Leave a failed board on the bench a while, as if the operator were reading it.
            board.unplug_at ||= Time.now + (bay.result == :pass ? @rng.rand(1.5..3.0) : 9)
            next if Time.now < board.unplug_at

            @boards.delete(port)
            @arrivals[port] = Time.now + @rng.rand(1.0..3.5)
          end
        end
      end

      def next_fault
        @count += 1
        @script.empty? ? FAULTS[@rng.rand(FAULTS.size)] : @script[(@count - 1) % @script.size]
      end
    end

    # The station checks and firmware bookkeeping, with nothing behind them.
    module AppSim
      def check_esptool(_say)
        Demo.lag(0.4)
        [:ok, 'esptool (simulated)']
      end

      def check_cloud(_say)
        Demo.lag(0.6)
        @config.preregister ? [:ok, 'Konnected Cloud (simulated)'] : super
      end

      def check_labels(_say)
        Demo.lag(0.3)
        label_printer[:enabled] ? [:ok, "#{label_printer[:name]} (simulated)"] : super
      end

      def sign_in(_say = nil)
        Demo.lag(0.5)
        nil
      end

      def missing_firmware(_firmwares)
        Demo.lag(0.8)
        []
      end
    end

    module DeviceSim
      def esptool(*args)
        board = Demo.bench.board(port)
        lines = []
        emit = lambda do |line, wait = 0.15|
          lines << line
          yield line if block_given?
          Demo.lag(wait)
        end
        emit.call('esptool v5.1.0')
        emit.call("Connecting to #{port}...", 0.9)
        board.attempts += 1
        if board.fault == :flash && board.attempts == 1
          emit.call('A fatal error occurred: Failed to connect to ESP32: No serial data received.', 0)
          return [false, lines]
        end
        emit.call("Connected to ESP32 on #{port}:")
        emit.call('Chip type:          ESP32-D0WD-V3 (revision v3.1)')
        emit.call("MAC:                #{board.mac.scan(/../).join(':')}")
        return [true, lines] if args.include?('chip_id')

        emit.call('Erasing flash (this may take a while)...', 1.4)
        (0..100).step(4) do |percent|
          emit.call(format('Writing at 0x%08x [%-20s] %5.1f%%', percent * 0x2000, '=' * (percent / 5), percent), 0.11)
        end
        emit.call('Hash of data verified.')
        emit.call('Hard resetting via RTS pin...', 0)
        [true, lines]
      end

      private

      def invoke_preregister(payload)
        Demo.lag(1.1)
        [200, { batch: payload[:batch] }.to_json]
      end

      def print_zpl_label
        Demo.lag(0.7)
      end

      def print_pdf_label
        Demo.lag(0.7)
      end
    end

    module NetworkSim
      def network_check
        board = Demo.bench.board(port)
        wait = board.fault == :network ? 8 : 3
        wait.downto(1) do |countdown|
          connect_ethernet_prompt(countdown)
          Demo.lag(1)
        end
        if board.fault == :network
          @bay.stage(:network, :fail, 'No network connection!')
          return false
        end
        ping_check("192.168.1.#{board.mac.hex % 200 + 20}")
      end

      private

      def ping_test(_ip)
        Demo.lag(1.6)
        0
      end
    end

    module ReportSim
      def read(port, timeout:)
        board = Demo.bench.board(port)
        station = Demo.station
        model = station.product[:klass].self_test_model
        say = lambda do |text, wait|
          yield text if block_given?
          Demo.lag(wait)
        end
        say.call('booting', 0.8)
        say.call('wifi scan', 1.2)
        bad = board.fault == :test
        ssid = station.self_test_settings[:wifi_ssid].presence || 'konnected'
        results = if model == 'GDOv2-S'
          say.call('waiting for harness: put the unit under the range box', 2.2)
          say.call('range sensor steady', 0.4)
          say.call('waiting for harness: press the terminal block on', 2.4)
          say.call('switching relay and STR', 0.8)
          [
            'range_sensor PASS median=142 min=141 max=145 n=8/8 want=140+/-5 spread<=5',
            'terminal_contact PASS contact after 2380ms',
            bad ? 'relay_close FAIL IN never followed the relay' : 'relay_close PASS closed after 7099ms',
            'relay_open PASS open after 19ms', 'str_on PASS closed after 18ms', 'str_off PASS open after 19ms'
          ]
        else
          say.call('waiting for harness contact', 2.4)
          say.call('bus echo 1200 8E1', 0.6)
          say.call('bus echo 9600 8N1', 0.6)
          [
            'bus_idle PASS busy=0/200', 'echo_1200_8e1 PASS rx=32/32',
            bad ? 'echo_9600_8n1 FAIL rx=0/32' : 'echo_9600_8n1 PASS rx=32/32'
          ]
        end
        text = ["KTEST BEGIN format=#{SelfTestReport::FORMAT} fw=1.1.1 mac=#{board.mac} model=#{model}"]
        text.concat(results.map { |r| "KTEST #{r}" })
        text << 'KTEST wifi_scan PASS aps=12 best=-44 min=-80' << "KTEST wifi_ap INFO -44 \"#{ssid}\""
        text << "KTEST END #{bad ? 'FAIL' : 'PASS'}"
        SelfTestReport::Parser.new << "#{text.join("\n")}\n"
      end
    end

    module SheetSim
      def append(_row)
        Demo.lag(0.6)
        @demo_row = (@demo_row || 141) + 1
      end
    end
  end
end
