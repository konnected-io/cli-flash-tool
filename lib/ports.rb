# The USB serial ports boards show up on. A seam, so demo mode can plug in boards that
# don't exist.
module Ports
  class << self
    def list(pattern)
      Dir[pattern].sort
    end

    def present?(port)
      File.exist?(port)
    end
  end
end
