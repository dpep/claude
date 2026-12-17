# frozen_string_literal: true

module PrLinks
  # What runs learn, kept beside the log, a JSON object per file. `update` is the only way
  # to write one, since runs in parallel would undo each other's.
  module State
    module_function

    def path(name)
      File.join(File.dirname(Log.path), name)
    end

    def load(name)
      v = JSON.parse(File.read(path(name)))
      v.is_a?(Hash) ? v : {}
    rescue SystemCallError, JSON::ParserError
      {}
    end

    # Yields the object as it is now, to change in place, then saves it.
    def update(name)
      lock(name) do
        state = load(name)
        yield(state).tap { save(name, state) }
      end
    end

    # One process at a time, where the directory can be written to.
    def lock(name, &block)
      file = begin
        FileUtils.mkdir_p(File.dirname(path(name)))
        File.open("#{path(name)}.lock", File::RDWR | File::CREAT)
      rescue SystemCallError
        return block.call
      end
      begin
        file.flock(File::LOCK_EX)
        block.call
      ensure
        file.close
      end
    end

    def save(name, value)
      FileUtils.mkdir_p(File.dirname(path(name)))
      tmp = "#{path(name)}.#{Process.pid}"
      File.write(tmp, JSON.pretty_generate(value) + "\n")
      File.rename(tmp, path(name))
    rescue SystemCallError
      nil # it is learned again next time
    end

    private_class_method :lock, :save
  end
end
