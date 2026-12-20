require_relative 'ui'

module Console
  # The masthead at the top of every screen.
  module Banner
    LOGO = [
      '█▄▀ █▀█ █▄ █ █▄ █ █▀▀ █▀▀ ▀█▀ █▀▀ █▀▄',
      '█ █ █▄█ █ ▀█ █ ▀█ ██▄ █▄▄  █  ██▄ █▄▀'
    ].freeze

    module_function

    # title/subtitle sit beside the logo, right_top/right_bottom at the right edge (already
    # painted, or nil). slim: one line, for short terminals.
    def lines(w, title:, subtitle: nil, right_top: nil, right_bottom: nil, slim: false)
      if slim
        left = UI.paint('▐', :blue) + UI.paint(' KONNECTED ', :black, :bold, bg: :blue) + UI.paint('▌', :blue) +
               " #{UI.paint(title, :ice, :bold)}#{subtitle ? UI.paint(" · #{subtitle}", :dim) : ''}"
        return [UI.spread(left, [right_top, right_bottom].compact.join(UI.paint(' · ', :faint)), w)]
      end
      [
        UI.paint('▄' * w, :navy),
        UI.spread("  #{UI.paint(LOGO[0], :blue, :bold)}   #{UI.paint(title, :ice, :bold)}", "#{right_top} ", w),
        UI.spread("  #{UI.paint(LOGO[1], :sky, :bold)}   #{UI.paint(subtitle.to_s, :dim)}", "#{right_bottom} ", w),
        UI.paint('▀' * w, :navy)
      ]
    end
  end
end
