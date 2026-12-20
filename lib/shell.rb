require 'set'

# Runs the command-line tools the station depends on (esptool, ping, lp...).
#
# Each child gets its own process group, so a Ctrl-C at the console (which the terminal
# sends to the whole foreground group) doesn't kill a flash that is half written. The
# console decides what to stop: Shell.kill_all.
module Shell
  @pids = Set.new
  @lock = Mutex.new

  class << self
    # Runs argv, yielding each line of its combined output as it arrives. Lines end at a
    # newline or a carriage return, so progress that a tool redraws in place comes through
    # live. Returns true if the command exited successfully.
    def stream(*argv)
      IO.popen(argv.map(&:to_s), err: %i[child out], in: File::NULL, pgroup: true) do |io|
        track(io.pid) do
          buf = +''
          begin
            loop do
              buf << io.readpartial(4096).force_encoding('UTF-8').scrub
              while (i = buf.index(/[\r\n]/))
                line = buf.slice!(0..i).chomp
                yield line unless line.strip.empty?
              end
            end
          rescue EOFError
            yield buf unless buf.strip.empty?
          end
        end
      end
      $?.success?
    end

    # => [combined output, success?]
    def capture(*argv)
      out = +''
      ok = stream(*argv) { |line| out << line << "\n" }
      [out, ok]
    end

    # Stop every command still running (the operator abandoned a run).
    def kill_all
      @lock.synchronize { @pids.to_a }.each do |pid|
        Process.kill('TERM', -pid)
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end
    end

    private

    def track(pid)
      @lock.synchronize { @pids << pid }
      yield
    ensure
      @lock.synchronize { @pids.delete(pid) }
    end
  end
end
