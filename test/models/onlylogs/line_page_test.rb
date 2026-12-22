require "test_helper"

class Onlylogs::LinePageTest < ActiveSupport::TestCase
  test "after 0 starts at the first line and gives every line its offset" do
    page = after("one\ntwo\nthree\n", 0)

    assert_equal [[0, "one"], [4, "two"], [8, "three"]], page.lines.map { |line| [line.offset, line.text] }
    assert_equal [0, 14], [page.start_offset, page.end_offset]
  end

  test "before the end of the file returns the last lines in file order" do
    page = before("one\ntwo\nthree\n", 14, max_lines: 2)

    assert_equal [[4, "two"], [8, "three"]], page.lines.map { |line| [line.offset, line.text] }
    assert_equal [4, 14], [page.start_offset, page.end_offset]
  end

  test "there is nothing before the start or after the end" do
    assert_empty_page 0, before("one\ntwo\n", 0)
    assert_empty_page 8, after("one\ntwo\n", 8)
  end

  test "an empty file has empty pages" do
    assert_empty_page 0, before("", 0)
    assert_empty_page 0, after("", 0)
  end

  test "an offset inside a line counts as the start of that line" do
    content = "one\ntwo\nthree\n"

    assert_equal ["one"], texts(before(content, 6))
    assert_equal ["two", "three"], texts(after(content, 6))
    assert_equal ["two", "three"], texts(after(content, 7))
  end

  test "offsets outside the file are clamped" do
    assert_equal ["one"], texts(before("one\n", 999))
    assert_empty_page 4, after("one\n", 999)
    assert_equal ["one"], texts(after("one\n", -5))
  end

  test "an incomplete last line is left out" do
    content = "one\ntwo\nincompl"

    assert_equal ["one", "two"], texts(before(content, content.bytesize))
    assert_equal ["one", "two"], texts(after(content, 0))
    assert_empty_page 8, after(content, 8)
    assert_empty_page 0, after("incompl", 0)
  end

  test "offsets count raw bytes, also for multi-byte, invalid and CRLF lines" do
    page = after("zürich\n\xFF\xFEbad\r\n\n日本\n".b, 0)

    assert_equal [[0, "zürich"], [8, "\uFFFD\uFFFDbad"], [15, ""], [16, "日本"]],
      page.lines.map { |line| [line.offset, line.text] }
    assert_equal 23, page.end_offset
  end

  test "a line longer than a page is truncated and does not stop paging" do
    content = "one\n#{"x" * 100}\ntwo\n"
    limits = {max_bytes: 10}

    forwards = after(content, 4, **limits)
    backwards = before(content, 105, **limits)

    [forwards, backwards].each do |page|
      assert_equal ["x" * 10], texts(page)
      assert page.lines.first.truncated
      assert_equal [4, 105], [page.start_offset, page.end_offset]
    end
    assert_equal ["one"], texts(before(content, 4, **limits))
    assert_equal ["two"], texts(after(content, 105, **limits))
  end

  test "a line is truncated only when some of its text is missing" do
    {
      "x" * 9 => false, "x" * 10 => false, "x" * 11 => true, "x" * 12 => true, "#{"x" * 10}\r" => true
    }.each do |text, truncated|
      ["\n", "\r\n"].each do |line_ending|
        next if text.end_with?("\r") && line_ending == "\n"

        content = "one\n#{text}#{line_ending}"

        [after(content, 4, max_bytes: 10), before(content, content.bytesize, max_bytes: 10)].each do |page|
          line = page.lines.last
          assert_equal [text.byteslice(0, 10), truncated], [line.text, line.truncated], (text + line_ending).inspect
        end
      end
    end
  end

  test "adjacent pages have no gaps or overlaps in either direction" do
    random = Random.new(42)
    alphabet = ["a", "ü", "日", "\xFF".b, "\r", " "].map(&:b)

    50.times do
      raw_lines = Array.new(random.rand(1..60)) { Array.new(random.rand(0..25)) { alphabet.sample(random: random) }.join.b + "\n".b }
      content = raw_lines.join.b
      offsets = raw_lines.each_with_object([0]) { |line, all| all << all.last + line.bytesize }

      limits = {max_bytes: random.rand(1..40), max_lines: random.rand(1..5)}

      with_io(content + "incomplete".b) do |io|
        assert_equal offsets[..-2], walk_forwards(io, limits), limits.inspect
        assert_equal offsets[..-2], walk_backwards(io, limits), limits.inspect
      end
    end
  end

  test "carries the size and the inode of the file it was read from" do
    with_io("one\n") do |io|
      page = Onlylogs::LinePage.after(io, 0)

      assert_equal 4, page.file_size
      assert_equal io.stat.ino, page.inode
    end
  end

  test "File reads the pages around an offset" do
    path = File.expand_path("../../fixtures/files/log_file_100_lines.txt", __dir__)
    file = Onlylogs::File.new(path)
    offset = File.size(path) / 2

    read = texts(file.page_before(offset)) + texts(file.page_after(offset))

    assert_equal File.readlines(path).select { |line| line.end_with?("\n") }.map(&:chomp), read
  end

  private

  def before(content, offset, **limits) = with_io(content) { |io| Onlylogs::LinePage.before(io, offset, **limits) }

  def after(content, offset, **limits) = with_io(content) { |io| Onlylogs::LinePage.after(io, offset, **limits) }

  def texts(page) = page.lines.map(&:text)

  def with_io(content)
    Tempfile.create("line_page", binmode: true) do |io|
      io.write(content)
      io.flush
      yield io
    end
  end

  def assert_empty_page(offset, page)
    assert_empty page.lines
    assert_equal [offset, offset], [page.start_offset, page.end_offset]
  end

  def walk_forwards(io, limits, position = 0)
    offsets = []
    until (page = Onlylogs::LinePage.after(io, position, **limits)).lines.empty?
      assert_equal position, page.start_offset
      offsets.concat(page.lines.map(&:offset))
      position = page.end_offset
    end
    offsets
  end

  def walk_backwards(io, limits)
    offsets = []
    position = Onlylogs::LinePage.after(io, io.size).end_offset
    until (page = Onlylogs::LinePage.before(io, position, **limits)).lines.empty?
      assert_equal position, page.end_offset
      offsets.unshift(*page.lines.map(&:offset))
      position = page.start_offset
    end
    offsets
  end
end
