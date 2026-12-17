# frozen_string_literal: true

module PrLinks
  # Where a run's time goes, and the --timeout that ends it. The deadline is checked
  # only between steps and while waiting on a process or a server, never mid-write.
  module Steps
    # An inherited GIT_DIR would point git, and the tools that run it, at some other repository.
    GIT_ENV = { "GIT_DIR" => nil, "GIT_WORK_TREE" => nil, "GIT_INDEX_FILE" => nil }.freeze

    module_function

    def start
      @started = Log.clock
      @spent = Hash.new(0.0)
      @step = @limit = nil
    end

    def limit(seconds)
      @limit = seconds
    end

    # A step inside another counts toward the outer one, so the steps add up to the run.
    def time(step)
      raise TimedOut, "#{expired}, before #{step}" if left&.zero?
      return yield if @step

      began = Log.clock
      @step = step
      begin
        yield
      ensure
        @spent[step] += Log.clock - began
        @step = nil
      end
    end

    # Seconds until the deadline, or nil without one.
    def left
      @limit && [@started + @limit - Log.clock, 0].max
    end

    def check!
      return unless left&.zero?

      raise TimedOut, "#{expired}, during #{@step}#{"; the edit may have gone through" if @step == "gh pr edit"}"
    end

    def expired
      "timed out after #{@limit.to_s.delete_suffix(".0")}s"
    end

    def elapsed
      (Log.clock - @started).round(1)
    end

    # {step => seconds}, slowest first, without what rounds to nothing.
    def spent
      other = Log.clock - @started - @spent.values.sum
      @spent.merge("other" => other).map { |k, v| [k, v.round(1)] }.select { |_, v| v.positive? }.sort_by { |_, v| -v }.to_h
    end

    # Open3.capture3, except that the deadline kills the command and all it started.
    # Only then does it get its own process group: there, it cannot prompt on the terminal.
    def capture(env, *cmd, stdin_data: "", **opts)
      env = GIT_ENV.merge(env)
      return Open3.capture3(env, *cmd, stdin_data: stdin_data, **opts) unless @limit

      Open3.popen3(env, *cmd, pgroup: true, **opts) do |stdin, stdout, stderr, process|
        readers = [stdout, stderr].map { |io| Thread.new { io.read } }
        writer = Thread.new do
          stdin.write(stdin_data)
        rescue Errno::EPIPE
          nil # it exited without reading
        ensure
          stdin.close
        end
        begin
          done = [*readers, process].all? { |t| t.join(left) }
        ensure
          [*readers, writer].each(&:kill) unless done
          kill_group(process) unless done
        end
        check! unless done
        [*readers.map(&:value), process.value]
      end
    end

    def kill_group(process)
      Process.kill("TERM", -process.pid)
      process.join(1)
      Process.kill("KILL", -process.pid)
    rescue SystemCallError
      nil # already gone
    end

    start
  end
end
