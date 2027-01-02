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

    test "render_log_line includes byte_offset and expand button for static searches" do
      subscribe
      result = subscription.send(:render_log_line, "test log line", byte_offset: 1000, show_expand_button: true)

      assert result.is_a?(Hash)
      assert_equal 1000, result[:byte_offset]
      assert_equal true, result[:show_expand_button]
      assert result[:content].present?
    end

    test "render_log_line omits byte_offset and expand button for live mode" do
      subscribe
      result = subscription.send(:render_log_line, "test log line")

      assert result.is_a?(Hash)
      assert_nil result[:byte_offset]
      assert_equal false, result[:show_expand_button]
      assert result[:content].present?
    end

    test "a search in a range returns its first and its last match" do
      ::File.write(@temp_file.path, "error 1\nok 2\nerror 3\nok 4\nerror 5\n")
      subscribe

      perform :initialize_watcher, initialize_data(filter: "error", start_position: 8, end_position: 26)
      assert_equal ["error 3"], sent_contents

      connection.transmissions.clear
      perform :initialize_watcher, initialize_data(filter: "error", start_position: 8, end_position: 34)
      assert_equal ["error 3", "error 5"], sent_contents
    end

    test "a range without a filter keeps the lines that are whole, the last of the file too" do
      ::File.write(@temp_file.path, "line 1\nline 2\nline 3\n")
      subscribe

      perform :initialize_watcher, initialize_data(start_position: 7, end_position: 21)
      assert_equal ["line 2", "line 3"], sent_contents
    end

    test "a range that cuts a line leaves out its beginning and completes its end" do
      ::File.write(@temp_file.path, "line 1\nline 2\nline 3\nline 4\n")
      subscribe

      [nil, "line"].each do |filter|
        connection.transmissions.clear
        perform :initialize_watcher, initialize_data(filter: filter, start_position: 3, end_position: 16)
        assert_equal ["line 2", "line 3"], sent_contents, "with filter #{filter.inspect}"
      end
    end

    test "a search in a range says when it reached the limit of results" do
      Onlylogs.configuration.max_line_matches = 2
      subscribe
      perform :initialize_watcher, initialize_data(filter: "line", start_position: 7, end_position: @file_size)

      assert_equal 2, sent_contents.size
      assert_equal "Search finished. Search results limit reached.", transmissions.last["content"]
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

    def wait_for_transmission(action, within: 3)
      deadline = Time.now + within
      until (found = transmissions.find { |t| t["action"] == action })
        flunk "no #{action} transmission within #{within}s: #{transmissions.inspect}" if Time.now > deadline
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
