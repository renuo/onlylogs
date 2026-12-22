module Onlylogs
  class File
    attr_reader :path, :last_position, :inode

    def initialize(path, last_position: 0)
      self.path = path
      self.last_position = last_position
      validate!
      @inode = ::File.stat(path).ino
    end

    QUERIES_DATABASE = "queries.sqlite3"

    # The saved queries of this file's directory, shared by all log files in it, newest first.
    def queries = QueriesRecord.bound_to(queries_database_path) { Query.newest_first }

    # Connects Query to the database of this file's directory.
    def with_database(create: true, &) = QueriesRecord.with_database(queries_database_path, create: create, &)

    def queries_database_path = ::File.join(::File.dirname(path), Onlylogs.configuration.database_dir, QUERIES_DATABASE)

    def go_to_position(position)
      return if position < 0

      self.last_position = position
    end

    # Yields new lines as LinePages until the file is rotated away from under its name;
    # then returns, since the position no longer means anything on the file now there.
    def watch
      loop do
        return if @watch_stopped

        loop do
          return if rotated?

          page = read_new_page
          break unless page

          yield page
          break if page.end_offset == page.file_size
        end

        sleep 0.5
      end
    end

    # Makes a watch running in another thread return, also while nothing is written.
    def stop_watch
      @watch_stopped = true
    end

    # A rename rotation puts another inode under the name, a copytruncate rotation
    # keeps the inode but makes the file smaller than what was already read.
    def rotated?
      return true unless exist?

      stat = ::File.stat(path)
      stat.ino != @inode || stat.size < last_position
    end

    def size
      ::File.size(path)
    end

    def exist?
      ::File.exist?(path)
    end

    def text_file?
      self.class.text_file?(path)
    end

    def self.text_file?(path)
      return false unless ::File.exist?(path)
      return false if ::File.zero?(path)

      # Read first chunk and check for null bytes (binary indicator)
      ::File.open(path, "rb") do |file|
        chunk = file.read(8192) || ""
        # If it contains null bytes, it's likely binary
        return false if chunk.include?("\x00")
      end

      true
    end

    def page_before(offset) = ::File.open(path, "rb") { |io| LinePage.before(io, offset) }

    def page_after(offset) = ::File.open(path, "rb") { |io| LinePage.after(io, offset) }

    # +timeout+ is in seconds and defaults to nil, meaning unbounded. See
    # Grep.grep.
    def grep(filter, regexp_mode: false, case_sensitive: true, start_position: 0, end_position: nil,
      max_matches: Onlylogs.max_line_matches, timeout: nil, &block)
      Grep.grep(filter, path, regexp_mode: regexp_mode, case_sensitive: case_sensitive,
        start_position: start_position, end_position: end_position, max_matches: max_matches,
        timeout: timeout) do |content|
        yield content
      end
    end

    private

    attr_writer :path, :last_position

    def read_new_page
      return if size <= last_position

      page = page_after(last_position)
      return if page.lines.empty? || page.inode != inode

      self.last_position = page.end_offset
      page
    rescue Errno::ENOENT # rotated away just now
      nil
    end

    def validate!
      raise Error, "File not found: #{path}" unless exist?
    end
  end
end
