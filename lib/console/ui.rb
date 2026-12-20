require 'io/console'
require 'monitor'

# Terminal UI toolkit for the flash station console. Same look and building blocks as the
# fulfillment console in konnected-ops (lib/console/ui.rb), but full-screen: there is no
# scrollback. One "screen" renderer owns the whole display and is redrawn in place by a
# ticker thread, with an optional "overlay" (a menu, a prompt) drawn beneath it.
#
# While the console runs, the terminal is in cbreak/no-echo mode on the alternate screen and
# $stdout/$stderr are replaced with UI::Capture, so a stray puts from a library shows up as
# a notice instead of corrupting the display.
module UI
  OUT = STDOUT
  LOCK = Monitor.new
  SPINNER = %w[⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏].freeze
  MAX_WIDTH = 100

  # Konnected brand blue (#3f75ff) and green (#47f5a3) from konnected.io, plus a CRT amber.
  COLORS = {
    blue:  [63, 117, 255],
    sky:   [138, 172, 255],
    ice:   [222, 232, 255],
    dim:   [104, 120, 172],
    faint: [58, 72, 122],
    navy:  [24, 38, 92],
    green: [71, 245, 163],
    amber: [255, 186, 82],
    red:   [255, 98, 112],
    black: [8, 12, 28]
  }.freeze

  ANSI = /\e\[[0-9;?]*[A-Za-z]|\e\]8;;[^\e\a]*(?:\e\\|\a)/

  Notice = Struct.new(:text, :at)

  @started = false
  @frame = 0
  @screen = nil
  @overlay = nil
  @notice = nil

  class << self
    attr_reader :frame

    def started?
      @started
    end

    # ---------------------------------------------------------------- lifecycle

    def start!
      return if @started
      raise 'The flash station console needs an interactive terminal' unless STDIN.tty? && OUT.tty?
      @stty = `stty -g`.strip
      # cbreak, no echo; noflsh so Ctrl-C doesn't discard a half-written frame
      system('stty', '-echo', '-icanon', 'noflsh', 'min', '1', 'time', '0')
      @real_stdout, @real_stderr = $stdout, $stderr
      $stdout = Capture.new
      $stderr = Capture.new
      OUT.sync = true
      OUT.write("\e[?1049h\e[?25l\e[2J\e[H")
      @started = true
      @ticker = Thread.new do
        loop do
          sleep 0.08
          @frame += 1
          begin
            repaint
          rescue StandardError
            nil
          end
        end
      end
      at_exit { stop! }
    end

    def stop!
      return unless @started
      @ticker&.kill
      LOCK.synchronize do
        @started = false
        @screen = @overlay = nil
        OUT.write("\e[0m\e[?25h\e[?1049l")
      end
      $stdout, $stderr = @real_stdout, @real_stderr
      system('stty', @stty) unless @stty.to_s.empty?
    end

    # ---------------------------------------------------------------- geometry & style

    def cols
      c = (IO.console&.winsize || [24, 80])[1]
      c = 80 if c.to_i < 40
      c
    end

    def rows
      r = (IO.console&.winsize || [24, 80])[0]
      r.to_i < 8 ? 24 : r
    end

    # usable content width
    def width
      [cols - 1, MAX_WIDTH].min
    end

    def color?
      return @color unless @color.nil?
      @color = OUT.tty? && ENV['NO_COLOR'].nil? && ENV['TERM'] != 'dumb'
    end

    def truecolor?
      return @truecolor unless @truecolor.nil?
      @truecolor = ENV['COLORTERM'].to_s =~ /truecolor|24bit/i || ENV['TERM_PROGRAM'] == 'iTerm.app' ? true : false
    end

    def paint(text, fg = nil, *attrs, bg: nil)
      text = text.to_s
      return text unless color?
      codes = []
      codes << 1 if attrs.include?(:bold)
      codes << 4 if attrs.include?(:underline)
      codes << 7 if attrs.include?(:reverse)
      codes << color_code(fg, 38) if fg
      codes << color_code(bg, 48) if bg
      return text if codes.empty?
      "\e[#{codes.join(';')}m#{text}\e[0m"
    end

    def plain(str)
      str.to_s.gsub(ANSI, '')
    end

    def char_width(ch)
      o = ch.ord
      return 0 if o == 0x200d || (0x300..0x36f).cover?(o) || (0xfe00..0xfe0f).cover?(o)
      return 2 if (0x1100..0x115f).cover?(o) || (0x2e80..0xa4cf).cover?(o) || (0xac00..0xd7a3).cover?(o) ||
                  (0xf900..0xfaff).cover?(o) || (0xfe30..0xfe6f).cover?(o) || (0xff00..0xff60).cover?(o) ||
                  (0xffe0..0xffe6).cover?(o) || (0x1f300..0x1faff).cover?(o) || (0x20000..0x3fffd).cover?(o)
      1
    end

    def vwidth(str)
      plain(str).each_char.sum { |ch| char_width(ch) }
    end

    # truncate to a visible width, keeping escape sequences intact
    def clip(str, max)
      str = str.to_s
      return str if vwidth(str) <= max
      out = +''
      used = 0
      str.scan(/#{ANSI}|./m) do |tok|
        if tok.start_with?("\e")
          out << tok
        else
          w = char_width(tok)
          break if used + w > max - 1
          out << tok
          used += w
        end
      end
      out << '…'
      out << "\e[0m" if str.include?("\e")
      out
    end

    def pad(str, w)
      str = clip(str, w)
      str + ' ' * [w - vwidth(str), 0].max
    end

    # left text and right text on one line of width w
    def spread(left, right, w)
      right = clip(right, w)
      left = clip(left, [w - vwidth(right) - 1, 0].max)
      left + ' ' * [w - vwidth(left) - vwidth(right), 0].max + right
    end

    def spinner(color = :sky)
      paint(SPINNER[@frame % SPINNER.size], color)
    end

    def cursor
      (@frame / 6).even? ? paint('█', :sky) : ' '
    end

    # true for half of every `period` frames: for things that should pulse
    def blink?(period = 12)
      (@frame % period) < period / 2
    end

    def bar(fraction, w, color = :blue)
      fraction = fraction.to_f.clamp(0.0, 1.0)
      filled = (w * fraction).round
      paint('▰' * filled, color) + paint('▱' * (w - filled), :faint)
    end

    def clock(seconds)
      seconds = seconds.to_i
      seconds >= 3600 ? format('%d:%02d:%02d', seconds / 3600, seconds / 60 % 60, seconds % 60) : format('%d:%02d', seconds / 60, seconds % 60)
    end

    # A framed box. Returns an array of lines exactly w wide.
    def box(lines, w: width, title: nil, right: nil, footer: nil, footer_right: nil, color: :blue, double: false)
      tl, tr, bl, br, h, v = double ? %w[╔ ╗ ╚ ╝ ═ ║] : %w[┌ ┐ └ ┘ ─ │]
      edge = lambda do |l, r, left_text, right_text|
        inner = w - 2
        lt = left_text ? "#{h} #{left_text} " : ''
        rt = right_text ? " #{right_text} #{h}" : ''
        lt = clip(lt, [inner - vwidth(rt), 0].max) if vwidth(lt) + vwidth(rt) > inner
        fill = [inner - vwidth(lt) - vwidth(rt), 0].max
        paint(l, color) + recolor_edge(lt, h, color) + paint(h * fill, color) + recolor_edge(rt, h, color) + paint(r, color)
      end
      out = [edge.call(tl, tr, title, right)]
      lines.each do |line|
        out << paint(v, color) + ' ' + pad(line, w - 4) + ' ' + paint(v, color)
      end
      out << edge.call(bl, br, footer, footer_right)
      out
    end

    def key_hint(key, text)
      paint(" #{key} ", :black, :bold, bg: :sky) + ' ' + paint(text, :dim)
    end

    # ---------------------------------------------------------------- display

    # Set the screen renderer: a callable taking (width, height) and returning lines.
    def screen=(renderer)
      LOCK.synchronize do
        @screen = renderer
        repaint if @started
      end
    end

    def refresh
      repaint if @started
    end

    # Never show notices matching this pattern (a chatty library).
    def mute(pattern)
      (@muted ||= []) << pattern
    end

    # A one-line message from somewhere that has no place of its own on the screen (a
    # library's puts, a warning). Screens show the latest one for a few seconds.
    def notice(text)
      text = plain(text).strip
      return if text.empty? || @muted&.any? { |pattern| text =~ pattern }
      if @started
        @notice = Notice.new(text, Time.now)
      else
        OUT.puts text
      end
    end

    def current_notice(max_age = 8)
      n = @notice
      n && Time.now - n.at < max_age ? n.text : nil
    end

    # ---------------------------------------------------------------- input

    def drain_input
      loop { STDIN.read_nonblock(256) }
    rescue IO::WaitReadable, EOFError
      nil
    end

    # Returns a String for printable keys, a Symbol for special keys, nil on timeout.
    def read_key(timeout = nil)
      return nil unless IO.select([STDIN], nil, nil, timeout)
      ch = STDIN.getc
      raise Interrupt if ch.nil? || ch == "\u0003"
      case ch
      when "\r", "\n" then :enter
      when "\u007f", "\b" then :backspace
      when "\t" then :tab
      when "\e"
        return :esc unless IO.select([STDIN], nil, nil, 0.03)
        seq = STDIN.getc.to_s
        if ['[', 'O'].include?(seq)
          seq << STDIN.getc.to_s while IO.select([STDIN], nil, nil, 0.01) && seq !~ /[A-Za-z~]\z/ && seq.size < 8
          seq << STDIN.getc.to_s if seq.size == 1
        end
        { 'A' => :up, 'B' => :down, 'C' => :right, 'D' => :left }[seq[-1]] || :unknown
      else
        ch.ord < 32 ? :unknown : ch
      end
    end

    # Free-text prompt. Returns the stripped string, or nil if cancelled with ESC.
    def ask(prompt, hint: nil)
      buf = +''
      with_overlay(lambda do |_w|
        lines = ['', "  #{paint('?', :amber, :bold)} #{paint(prompt, :ice, :bold)} #{paint('›', :amber)} #{paint(buf, :ice)}#{cursor}"]
        lines << "    #{paint(hint, :dim)}" if hint
        lines
      end) do
        loop do
          case key = read_key(0.5)
          when :enter then return buf.strip
          when :esc then return nil
          when :backspace then buf.chop!
          when String then buf << key
          end
          refresh
        end
      end
    end

    def pause(text = 'Press any key to return to the menu')
      with_overlay(->(_w) { ['', "  #{paint(text, :dim)} #{cursor}"] }) do
        loop { break if read_key(0.5) }
      end
    end

    # The menu: every option has a hotkey that selects it at once; arrows + ENTER also work.
    #
    # options: array of { id:, key:, label:, hint: nil } and { section: 'TITLE' } dividers.
    # default: id of the option highlighted at first.
    #
    # Returns the id of the chosen option, or nil on ESC.
    def menu(title, options, default: nil, right: nil, footer: nil, color: :blue)
      opts = options.reject { |o| o.key?(:section) }
      keyed = opts.each_with_index.to_h { |o, i| [o[:key].to_s.downcase, i] }
      sel = opts.index { |o| o[:id] == default } || 0

      render = lambda do |w|
        body = []
        i = -1
        tight = options.size + 3 > rows # short terminal: drop the blank spacer rows
        options.each do |o|
          if o.key?(:section)
            body << paint(o[:section], :dim, :bold) unless tight && o[:section].empty?
          else
            i += 1
            on = sel == i
            body << render_option("#{on ? '▸' : ' '}#{"[#{o[:key].to_s.upcase}]".rjust(4)} #{o[:label]}", o[:hint], on, w - 4)
          end
        end
        foot = footer || '↑↓ move · ⏎ select · or press a key'
        [''] + box(body, w: w, title: paint(title, :ice, :bold), right: right.respond_to?(:call) ? right.call : right,
                         footer: paint(foot, :dim), double: true, color: color)
      end

      with_overlay(render) do
        loop do
          key = read_key(0.5)
          case key
          when nil then next
          when :up, :left then sel = (sel - 1) % opts.size
          when :down, :right, :tab then sel = (sel + 1) % opts.size
          when :esc then return nil
          when :enter then return opts[sel][:id]
          when String
            return opts[keyed[key.downcase]][:id] if keyed.key?(key.downcase)
          end
          refresh
        end
      end
    end

    private

    def render_option(text, hint, on, w)
      if on
        line = hint ? spread(text, "#{plain(hint)} ", w) : pad(text, w)
        paint(plain(line), :black, :bold, bg: :sky)
      else
        m = text.match(/\A(.)(\s*\[[^\]]+\])(.*)\z/m)
        left = m ? m[1] + paint(m[2], :blue, :bold) + paint(m[3], :ice) : paint(text, :ice)
        hint ? spread(left, "#{hint.include?("\e") ? hint : paint(hint, :dim)} ", w) : pad(left, w)
      end
    end

    def recolor_edge(text, h, color)
      return '' if text.empty?
      # text looks like "─ LABEL " or " LABEL ─": paint the rule chars, leave the label's own colors
      if text.start_with?(h)
        paint(h, color) + text[1..]
      else
        text[0..-2] + paint(h, color)
      end
    end

    def color_code(name, base)
      r, g, b = COLORS.fetch(name)
      if truecolor?
        "#{base};2;#{r};#{g};#{b}"
      else
        "#{base};5;#{16 + 36 * (r / 51.0).round + 6 * (g / 51.0).round + (b / 51.0).round}"
      end
    end

    def with_overlay(renderer)
      drain_input
      LOCK.synchronize do
        @overlay = renderer
        repaint
      end
      yield
    ensure
      LOCK.synchronize do
        @overlay = nil
        repaint if @started
      end
    end

    # Hold the output lock with Ctrl-C deferred, so a frame is never left half-drawn.
    def uninterrupted(&block)
      Thread.handle_interrupt(Exception => :never) { LOCK.synchronize(&block) }
    end

    # Redraw the whole display from the top-left corner. Because every frame is complete,
    # anything that scribbles on the terminal behind our back (a child process writing to
    # the tty) is wiped on the next tick.
    def repaint
      uninterrupted do
        next unless @started
        w = cols - 1
        h = rows
        below = @overlay ? @overlay.call(width) : []
        above = begin
          @screen ? @screen.call(width, [h - below.size, 1].max) : []
        rescue StandardError => e
          # never a frozen display with no explanation
          [paint(" DISPLAY ERROR  #{e.class}: #{e.message}", :red, :bold), paint(" #{e.backtrace&.first}", :dim)]
        end
        lines = (above.first([h - below.size, 0].max) + below).first(h)
        buf = +"\e[?2026h\e[H"
        lines.each_with_index do |l, i|
          buf << clip(l, w) << "\e[0m\e[K"
          buf << "\r\n" if i < lines.size - 1
        end
        buf << "\e[J\e[?2026l"
        OUT.write(buf)
      end
    end
  end

  # Stand-in for $stdout/$stderr while the console is running: complete lines become notices.
  class Capture
    def initialize
      @buf = +''
    end

    def write(*args)
      text = args.join
      @buf << text
      while (i = @buf.index("\n"))
        UI.notice(@buf.slice!(0..i).chomp)
      end
      text.bytesize
    end

    def puts(*args)
      args = [''] if args.empty?
      args.flatten.each { |a| write(a.to_s.end_with?("\n") ? a.to_s : "#{a}\n") }
      nil
    end

    def print(*args)
      write(*args.map(&:to_s))
      nil
    end

    def <<(obj)
      write(obj.to_s)
      self
    end

    def printf(fmt, *args)
      write(format(fmt, *args))
      nil
    end

    def flush
      self
    end

    def sync
      true
    end

    def sync=(val); end

    def tty?
      false
    end
    alias isatty tty?

    def close; end
  end
end
