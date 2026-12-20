require_relative 'ui'

module Console
  # One position on the bench: the board plugged into it, and how far that board is through
  # the pipeline. The device classes report here (stage, alert, pass!, fail!) and the
  # station draws each bay as a card.
  class Bay
    LABELS = {
      identify: 'IDENTIFY', testfw: 'TEST FW', test: 'SELF-TEST', confirm: 'CONFIRM', flash: 'FLASH',
      network: 'NETWORK', cloud: 'CLOUD', sheet: 'SHEET', label: 'LABEL'
    }.freeze

    Stage = Struct.new(:key, :state, :detail, :started, :elapsed, :progress)
    Last = Struct.new(:device_id, :result, :seconds)

    attr_reader :slot, :port, :last_port, :stages, :result, :reason, :alert, :question, :last, :released_at
    attr_accessor :thread, :device_id, :on_attention

    def initialize(slot)
      @slot = slot
      @stages = []
    end

    # ---------------------------------------------------------------- lifecycle

    # A board was plugged in: start a fresh pipeline.
    def load(port, stage_keys)
      @port = @last_port = port
      @stages = stage_keys.map { |k| Stage.new(k, :wait) }
      @device_id = @result = @reason = @alert = @alert_key = @question = nil
      @started_at = now
      @finished_at = nil
    end

    # The board was unplugged.
    def release!
      @last = Last.new(@device_id, @result, seconds) if @result
      @port = @device_id = @result = @reason = @alert = @question = nil
      @stages = []
      @released_at = now
    end

    def empty?
      @port.nil?
    end

    def working?
      !empty? && @result.nil?
    end

    def retryable?
      %i[fail retest].include?(@result)
    end

    def seconds
      @started_at ? (@finished_at || now) - @started_at : 0
    end

    # ---------------------------------------------------------------- reporting

    # Progress of one step. state: :run, :ok, :fail, :skip. progress: 0.0..1.0 while running.
    def stage(key, state, detail = nil, progress: nil)
      s = @stages.find { |st| st.key == key }
      @stages << (s = Stage.new(key, :wait)) unless s
      s.started = now if state == :run && s.state != :run
      s.elapsed = now - s.started if %i[ok fail].include?(state) && s.started
      s.state = state
      s.detail = detail.to_s unless detail.nil?
      s.progress = state == :run ? progress : nil
      @alert = nil
      s
    end

    # Something the operator has to do with their hands, now (connect ethernet, apply the
    # harness). Stays up until the next stage update.
    # key: alerts with the same key are one request (a countdown), announced once.
    def alert!(text, key: text)
      fresh = @alert_key != key
      @alert = text.to_s
      @alert_key = key
      @on_attention&.call if fresh
    end

    # A yes/no question for the operator about this board.
    def ask(question)
      @question = question
      @on_attention&.call
    end

    def answered
      @question = nil
    end

    def pass!
      finish(:pass, nil)
    end

    def fail!(reason)
      finish(:fail, reason)
    end

    # Not a verdict on the board: it has to go through again.
    def retest!(reason)
      finish(:retest, reason)
    end

    # The board's job has ended, one way or another: settle anything left open.
    def finalize!(error = nil)
      running = @stages.find { |s| s.state == :run }
      if error
        message = "#{error.class}: #{error.message}".gsub(/\s+/, ' ')
        stage(running.key, :fail, message) if running
        fail!(running ? "#{LABELS[running.key]}: #{message}" : "ERROR: #{message}") unless @result
      elsif @result.nil?
        failed = @stages.find { |s| s.state == :fail }
        stage(running.key, :fail) if running && !failed
        failed ||= running
        fail!(failed ? "#{LABELS[failed.key] || failed.key.to_s.upcase}: #{failed.detail}" : 'stopped before finishing')
      end
      @stages.each { |s| s.state = :skip if %i[wait run].include?(s.state) }
      @alert = @question = nil
    end

    # ---------------------------------------------------------------- drawing

    def attention?
      working? && !(@alert || @question).nil?
    end

    def color
      return :faint if empty?
      case @result
      when :pass then :green
      when :fail then :red
      when :retest then :amber
      else attention? ? :amber : :blue
      end
    end

    # selected: the operator picked this bay with its number key.
    # answerable: Y / N (or R) pressed now would apply to this bay.
    # compact: two lines instead of a four-line card.
    def lines(w, selected: false, answerable: false, compact: false)
      if compact
        right = right_text(port: false).to_s
        head = "#{chip(selected)} #{UI.pad(id_text, 13)} #{empty? ? '' : rail(w - 19 - UI.vwidth(right))}"
        return [UI.spread(head, right, w), "     #{UI.pad(status(w - 6, answerable), w - 6)}"]
      end
      body = empty? ? [status(w - 4, answerable), last_text] : [rail(w - 4), status(w - 4, answerable)]
      UI.box(body, w: w, title: "#{chip(selected)} #{id_text}", right: right_text, color: color, double: attention?)
    end

    private

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def finish(result, reason)
      @result = result
      @reason = reason
      @finished_at = now
    end

    def chip(selected)
      return UI.paint("▸#{@slot} ", :black, :bold, bg: :sky) if selected
      return UI.paint(" #{@slot} ", :dim, :bold, bg: :navy) if empty?
      UI.paint(" #{@slot} ", :black, :bold, bg: color)
    end

    def id_text
      return UI.paint('EMPTY', :faint, :bold) if empty?
      return UI.paint(@device_id, :ice, :bold) if @device_id
      UI.paint(working? ? 'identifying…' : 'unidentified', :dim)
    end

    def right_text(port: true)
      return nil if empty?
      tag = case @result
            when :pass then UI.paint('PASS', :green, :bold)
            when :fail then UI.paint('FAIL', :red, :bold)
            when :retest then UI.paint('RETEST', :amber, :bold)
            else attention? ? UI.paint(@question ? 'CONFIRM' : 'ACTION', :amber, :bold) : UI.paint('WORKING', :sky, :bold)
            end
      dot = UI.paint(' · ', :faint)
      name = port ? UI.paint(File.basename(@port).sub(/\Acu\./, ''), :dim) + dot : ''
      name + tag + dot + UI.paint(UI.clock(seconds), :sky)
    end

    # FLASH ━━ CLOUD ╌╌ LABEL: the pipeline, with a glyph for each stage's state.
    def rail(w)
      build = lambda do |all_labels|
        @stages.each_with_index.map do |s, i|
          text = stage_text(s, all_labels || %i[run fail].include?(s.state))
          text += " #{UI.paint(s.state == :ok ? '━━' : '╌╌', s.state == :ok ? :blue : :faint)} " if i < @stages.size - 1
          text
        end.join
      end
      full = build.call(true)
      UI.vwidth(full) <= w ? full : build.call(false)
    end

    def stage_text(s, with_label)
      asking = s.state == :run && @question
      glyph, label_color = case s.state
                           when :run then [asking ? UI.paint('?', :amber, :bold) : UI.spinner, :ice]
                           when :ok then [UI.paint('✔', :green), :sky]
                           when :fail then [UI.paint('✖', :red), :red]
                           when :skip then [UI.paint('–', :faint), :faint]
                           else [UI.paint('·', :faint), :faint]
                           end
      return glyph unless with_label
      "#{glyph} #{UI.paint(LABELS[s.key] || s.key.to_s.upcase, label_color, *(%i[run fail].include?(s.state) ? [:bold] : []))}"
    end

    def status(w, answerable)
      if empty?
        chevrons = 3.times.map { |i| UI.paint('›', (UI.frame / 4) % 3 == i ? :sky : :faint, :bold) }.join
        return "#{chevrons} #{UI.paint('plug in a board', :dim)}"
      end
      case @result
      when :pass
        return "#{UI.paint('✔ READY', :green, :bold)}  #{UI.paint('unplug it and load the next board', :dim)}"
      when :fail, :retest
        mark = @result == :fail ? UI.paint('✖ FAIL', :red, :bold) : UI.paint('▲ RETEST', :amber, :bold)
        hint = answerable ? "#{UI.key_hint('R', 'retry')} " : UI.paint("#{@slot} then R to retry ", :dim)
        return UI.spread("#{mark}  #{UI.paint(@reason, @result == :fail ? :red : :amber)}", hint, w)
      end
      if @question
        keys = answerable ? "#{UI.key_hint('Y', 'pass')}  #{UI.key_hint('N', 'fail')} " : UI.paint("press #{@slot}, then Y / N ", :amber, :bold)
        return UI.spread("#{UI.paint('?', :amber, :bold)} #{UI.paint(@question, :ice, :bold)}", keys, w)
      end
      if @alert
        return UI.blink? ? UI.paint(" #{@alert} ", :black, :bold, bg: :amber) : UI.paint(" #{@alert} ", :amber, :bold)
      end
      s = @stages.find { |st| st.state == :run } or return ''
      return UI.paint(s.detail, :sky) unless s.progress
      "#{UI.bar(s.progress, [w / 3, 12].max)} #{UI.paint(format('%3d%%', (s.progress * 100).round), :ice, :bold)}  #{UI.paint(s.detail, :sky)}"
    end

    def last_text
      return '' unless @last
      glyph = { pass: UI.paint('✔', :green), fail: UI.paint('✖', :red) }[@last.result] || UI.paint('▲', :amber)
      UI.paint('    last here: ', :faint) + glyph + UI.paint(" #{@last.device_id || 'unknown'} · #{UI.clock(@last.seconds)}", :faint)
    end
  end
end
