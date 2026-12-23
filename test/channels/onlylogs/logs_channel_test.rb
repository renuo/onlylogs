# frozen_string_literal: true

require "test_helper"

module Onlylogs
  class LogsChannelTest < ActionCable::Channel::TestCase
    setup do
      @temp_file = Tempfile.new(["test_log", ".log"])
      @temp_file.write("line 1\nline 2\nline 3\n")
      @temp_file.close

      # Configure the engine to permit the temp file so no mocking is needed.
      Onlylogs.instance_variable_set(:@configuration, nil)
      Onlylogs.configure do |config|
        config.log_file_patterns = [@temp_file.path]
      end

      @file_size = ::File.size(@temp_file.path)
      @encrypted_path = Onlylogs::SecureFilePath.encrypt(@temp_file.path)
    end

    teardown do
      @temp_file.unlink
      Onlylogs.instance_variable_set(:@configuration, nil)
    end

    # `initialize_watcher` clamps start/end positions into [0, file_size] before
    # reading. Out-of-range positions must not raise and must still complete the
    # search with a "finish" transmission.

    test "clamps negative start_position and still finishes" do
      subscribe
      perform :initialize_watcher, initialize_data(start_position: -42)

      assert_equal "finish", transmissions.last["action"]
    end

    test "clamps start_position exceeding file size and still finishes" do
      subscribe
      perform :initialize_watcher, initialize_data(start_position: @file_size + 1000)

      assert_equal "finish", transmissions.last["action"]
    end

    test "clamps negative end_position and still finishes" do
      subscribe
      perform :initialize_watcher, initialize_data(end_position: -50)

      assert_equal "finish", transmissions.last["action"]
    end

    test "clamps end_position exceeding file size and still finishes" do
      subscribe
      perform :initialize_watcher, initialize_data(end_position: @file_size + 1000)

      assert_equal "finish", transmissions.last["action"]
    end

    test "reads the whole file for valid positions" do
      subscribe
      perform :initialize_watcher, initialize_data(start_position: 0, end_position: @file_size)

      assert_equal "finish", transmissions.last["action"]
    end

    test "denies access to a non-permitted file" do
      subscribe
      encrypted_bad = Onlylogs::SecureFilePath.encrypt("/etc/passwd")
      perform :initialize_watcher, initialize_data(file_path: encrypted_bad)

      error = transmissions.find { |t| t["action"] == "error" }
      assert error, "expected an error transmission for a non-permitted file"
      assert_equal "Access denied", error["content"]
    end

    test "denies access when no file path token is supplied" do
      subscribe
      perform :initialize_watcher, initialize_data(file_path: nil)

      error = transmissions.find { |t| t["action"] == "error" }
      assert error, "expected an error transmission when no token is supplied"
      assert_equal "Access denied", error["content"]
      assert_empty transmissions.select { |t| t["action"] == "append_logs" },
        "must not stream any lines without a token"
    end

    test "denies access when the file path token is blank" do
      subscribe
      perform :initialize_watcher, initialize_data(file_path: "")

      error = transmissions.find { |t| t["action"] == "error" }
      assert error, "expected an error transmission for a blank token"
      assert_equal "Access denied", error["content"]
      assert_empty transmissions.select { |t| t["action"] == "append_logs" },
        "must not stream any lines for a blank token"
    end

    # Expand-around-line feature tests

    test "a live tail finishes with a reload button when the file is rotated" do
      subscribe
      perform :initialize_watcher, initialize_data(mode: "live")

      ::File.rename(@temp_file.path, "#{@temp_file.path}.rotated")
      ::File.write(@temp_file.path, "line 1 of the new file\n")

      finish = wait_for_transmission("finish")
      assert_includes finish["content"], "rotated"
      assert_includes finish["content"], 'data-action="click->log-streamer#reset"'
    ensure
      ::File.delete("#{@temp_file.path}.rotated") if ::File.exist?("#{@temp_file.path}.rotated")
    end

    test "a search matches case-sensitively unless told to ignore case" do
      subscribe
      perform :initialize_watcher, initialize_data(filter: "LINE 2")
      assert_empty sent_contents

      perform :initialize_watcher, initialize_data(filter: "LINE 2", case_insensitive: true)
      assert_equal ["line 2"], sent_contents
    end

    test "a live tail ignores case when told to" do
      subscribe
      perform :initialize_watcher, initialize_data(mode: "live", filter: "APPENDED", case_insensitive: "true")

      ::File.write(@temp_file.path, "an appended line\n", mode: "a")

      appended = wait_for_transmission("append_logs")
      assert_includes appended["lines"].map { |line| line["content"] }.join, "an appended line"
    ensure
      subscription.send(:cleanup_existing_operations)
    end

    test "live lines carry their byte offsets and the end of the page" do
      subscribe
      perform :initialize_watcher, initialize_data(mode: "live")

      sent = wait_for_transmission("append_logs")
      assert_equal [[0, "line 1"], [7, "line 2"], [14, "line 3"]],
        sent["lines"].map { |line| line.values_at("byte_offset", "content") }
      assert_equal 21, sent["end_offset"]
    ensure
      subscription.send(:cleanup_existing_operations)
    end

    test "a live tail says which file it follows and from where" do
      ::File.write(@temp_file.path, "#{"x" * 99}\n" * 200)
      subscribe
      perform :initialize_watcher, initialize_data(mode: "live")

      started = wait_for_transmission("live_started")
      assert_equal ::File.stat(@temp_file.path).ino.to_s, started["inode"]
      assert_equal 20_000 - LogsChannel::LIVE_TAIL_BYTES, started["start_offset"]
      assert_equal started["start_offset"], wait_for_transmission("append_logs").dig("lines", 0, "byte_offset")
    ensure
      subscription.send(:cleanup_existing_operations)
    end

    test "a live tail resumes at a given offset without losing or repeating lines" do
      subscribe
      perform :initialize_watcher, initialize_data(mode: "live", resume_from: 7, inode: ::File.stat(@temp_file.path).ino.to_s)
      wait_for_transmission("append_logs")
      ::File.write(@temp_file.path, "line 4\n", mode: "a")

      wait_until { sent_contents.size >= 3 }
      assert_equal ["line 2", "line 3", "line 4"], sent_contents
      started = wait_for_transmission("live_started")
      assert_equal [7, true], started.values_at("start_offset", "resumed")
    ensure
      subscription.send(:cleanup_existing_operations)
    end

    test "a live tail can be stopped and resumed at the same offset" do
      subscribe
      resume = initialize_data(mode: "live", resume_from: 14)

      perform :initialize_watcher, resume
      wait_until { sent_contents.size == 1 }
      perform :stop_watcher
      perform :initialize_watcher, resume

      wait_until { sent_contents.size == 2 }
      assert_equal ["line 3", "line 3"], sent_contents
    ensure
      subscription.send(:cleanup_existing_operations)
    end

    test "a running live tail resumes at the same offset again" do
      subscribe
      resume = initialize_data(mode: "live", resume_from: 14)

      2.times do |i|
        perform :initialize_watcher, resume
        wait_until { sent_contents.size == i + 1 }
      end

      assert_equal ["line 3", "line 3"], sent_contents
    ensure
      subscription.send(:cleanup_existing_operations)
    end

    test "a live tail starts over at the end when too much was missed" do
      line = "#{"x" * 99}\n"
      size = LogsChannel::MAX_RESUME_BYTES + 200
      ::File.write(@temp_file.path, line * (size / line.bytesize) + "#{"y" * (size % line.bytesize - 1)}\n")

      {200 => [200, true], 100 => [size - LogsChannel::LIVE_TAIL_BYTES, false]}.each do |resume_from, (start, resumed)|
        subscribe
        perform :initialize_watcher, initialize_data(mode: "live", resume_from: resume_from)

        started = transmissions.reverse.find { |t| t["action"] == "live_started" }
        assert_equal resumed, started["resumed"], "from #{resume_from}"
        assert_equal start / line.bytesize * line.bytesize, started["start_offset"], "from #{resume_from}"
      ensure
        subscription.send(:cleanup_existing_operations)
      end
    end

    test "a live tail does not resume in another file or past its end" do
      [{resume_from: 7, inode: "1"}, {resume_from: @file_size + 1}].each do |resume|
        subscribe
        perform :initialize_watcher, initialize_data(mode: "live", **resume)

        assert_includes transmissions.last["content"], "rotated", resume.inspect
        assert_empty sent_contents
      end
    end

    test "byte offsets in an unfiltered range read point at the true line starts" do
      lines = Array.new(12) { |i| "alpha-#{i}-#{"x" * (10 + i)}" }
      content = lines.map { |line| "#{line}\n" }.join
      ::File.write(@temp_file.path, content)

      # Start inside the first line, so the reader has a partial line to skip.
      subscribe
      perform :initialize_watcher, initialize_data(start_position: 3, end_position: content.bytesize)

      sent = transmissions.select { |t| t["action"] == "append_logs" }.flat_map { |t| t["lines"] }
      refute_empty sent, "expected the range read to send lines"

      sent.each do |line|
        offset = line["byte_offset"]
        text = line["content"]

        assert_equal text, content.byteslice(offset, text.bytesize),
          "line #{text.inspect} is labelled with offset #{offset}, which points at " \
          "#{content.byteslice(offset, text.bytesize).inspect}"
      end
    end

    private

    test "a filtered search that outruns the configured timeout finishes saying so" do
      Onlylogs.configuration.search_timeout = 1

      with_search_command(["sh", "-c", "sleep 30"]) do
        subscribe
        perform :initialize_watcher, initialize_data(filter: "anything")
      end

      assert_equal "finish", transmissions.last["action"]
      assert_match(/did not reach the end of the file/, transmissions.last["content"])
    end

    # Replaces the search with a command that never finishes, so the ceiling is
    # what ends it rather than the size of the fixture.
    def with_search_command(command)
      singleton = Onlylogs::Grep.singleton_class
      original = Onlylogs::Grep.method(:search_command)
      singleton.define_method(:search_command) { |*, **| command }

      yield
    ensure
      singleton.define_method(:search_command, original)
    end

    def wait_for_transmission(action)
      wait_until { transmissions.find { |t| t["action"] == action } }
    end

    def wait_until(within: 3)
      deadline = Time.now + within
      until (found = yield)
        flunk "nothing within #{within}s: #{transmissions.inspect}" if Time.now > deadline
        sleep 0.05
      end
      found
    end

    def sent_contents
      transmissions.select { |t| t["action"] == "append_logs" }.flat_map { |t| t["lines"] }.map { |line| line["content"] }
    end

    def initialize_data(overrides = {})
      {file_path: @encrypted_path, mode: "static", start_position: 0, end_position: nil}.merge(overrides)
    end
  end
end
