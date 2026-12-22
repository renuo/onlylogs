module Onlylogs
  class LinePage
    MAX_BYTES = 256 * 1024
    MAX_LINES = 2_000

    Line = Data.define(:offset, :text, :truncated)

    attr_reader :lines, :start_offset, :end_offset, :file_size, :inode

    def self.before(io, offset, **limits) = new(io, **limits).tap { |page| page.send(:load_before, offset) }

    def self.after(io, offset, **limits) = new(io, **limits).tap { |page| page.send(:load_after, offset) }

    def initialize(io, max_bytes: MAX_BYTES, max_lines: MAX_LINES)
      stat = io.stat
      @io = io
      @max_bytes = max_bytes
      @max_lines = max_lines
      @file_size = stat.size
      @inode = stat.ino
      @lines = []
    end

    private

    def load_before(offset)
      @start_offset = @end_offset = line_start(offset.clamp(0, file_size))
      return if end_offset.zero?

      from = [end_offset - @max_bytes, 0].max
      buffer = read(from, end_offset - from)
      skipped = from.zero? ? 0 : (buffer.index("\n") || buffer.bytesize - 1) + 1

      if skipped < buffer.bytesize
        @lines = split(buffer.byteslice(skipped..), from + skipped).last(@max_lines)
        @start_offset = lines.first.offset
      else
        @start_offset = line_start(end_offset - 1)
        @lines = [long_line(start_offset, end_offset)]
      end
    end

    def load_after(offset)
      @start_offset = @end_offset = line_start(offset.clamp(0, file_size))

      buffer = read(start_offset, @max_bytes)
      last_newline = buffer.rindex("\n")

      if last_newline
        complete = split(buffer.byteslice(0..last_newline), start_offset)
        @lines = complete.first(@max_lines)
        @end_offset = complete[@max_lines]&.offset || start_offset + last_newline + 1
      elsif (next_start = next_line_start(start_offset + buffer.bytesize))
        @lines = [long_line(start_offset, next_start)]
        @end_offset = next_start
      end
    end

    def split(buffer, offset)
      buffer.each_line("\n").map do |raw|
        line = Line.new(offset: offset, text: clean(raw.chomp), truncated: false)
        offset += raw.bytesize
        line
      end
    end

    def long_line(from, to)
      text = read(from, [to - from, @max_bytes + 2].min).chomp
      truncated = text.bytesize > @max_bytes
      text = text.byteslice(0, character_start(text, @max_bytes)) if truncated
      Line.new(offset: from, text: clean(text), truncated: truncated)
    end

    def character_start(text, index)
      3.times { index -= 1 if index > 0 && text.getbyte(index).between?(0x80, 0xBF) }
      index
    end

    def clean(text) = text.force_encoding(Encoding::UTF_8).scrub

    def line_start(offset)
      while offset > 0
        from = [offset - @max_bytes, 0].max
        newline = read(from, offset - from).rindex("\n")
        return from + newline + 1 if newline

        offset = from
      end

      0
    end

    def next_line_start(offset)
      until (chunk = read(offset, @max_bytes)).empty?
        newline = chunk.index("\n")
        return offset + newline + 1 if newline

        offset += chunk.bytesize
      end
    end

    def read(offset, length)
      length = [length, file_size - offset].min
      return "".b unless length.positive?

      @io.pread(length, offset)
    rescue EOFError
      "".b
    end
  end
end
