# frozen_string_literal: true

require "test_helper"
require "tmpdir"

module Onlylogs
  class LinesControllerTest < ActionDispatch::IntegrationTest
    CONTENT = "one\ntwo\nthree\n"

    setup do
      @temp_dir = Dir.mktmpdir
      @log_file_path = ::File.join(@temp_dir, "test.log")
      ::File.write(@log_file_path, CONTENT)

      @original_config = Onlylogs.configuration.then do |current|
        {
          log_file_patterns: current.log_file_patterns,
          disable_basic_authentication: current.disable_basic_authentication,
          basic_auth_user: current.basic_auth_user,
          basic_auth_password: current.basic_auth_password,
          authorize_log_file: current.authorize_log_file
        }
      end

      Onlylogs.configure do |config|
        config.disable_basic_authentication = true
        config.log_file_patterns = [::File.join(@temp_dir, "*.log")]
      end
    end

    teardown do
      FileUtils.remove_entry(@temp_dir)

      Onlylogs.configure do |config|
        @original_config.each { |name, value| config.public_send(:"#{name}=", value) }
      end
    end

    test "returns the lines after an offset with their offsets" do
      get_lines(after: 4)

      assert_response :success
      assert_equal [[4, "two"], [8, "three"]], returned_lines
      assert_equal({"start_offset" => 4, "end_offset" => 14, "file_size" => 14, "inode" => inode},
        response.parsed_body.except("lines"))
    end

    test "returns the lines before an offset in file order" do
      get_lines(before: 8)

      assert_response :success
      assert_equal [[0, "one"], [4, "two"]], returned_lines
      assert_equal [0, 8], response.parsed_body.values_at("start_offset", "end_offset")
    end

    test "returns no lines before the start and after the end" do
      get_lines(before: 0)
      assert_response :success
      assert_empty returned_lines

      get_lines(after: CONTENT.bytesize)
      assert_response :success
      assert_empty returned_lines
    end

    test "returns no lines for an empty file" do
      ::File.write(@log_file_path, "")

      get_lines(after: 0)

      assert_response :success
      assert_empty returned_lines
    end

    test "escapes HTML in the lines" do
      ::File.write(@log_file_path, "<script>alert(1)</script>\n")

      get_lines(after: 0)

      assert_equal "&lt;script&gt;alert(1)&lt;/script&gt;", returned_lines.dig(0, 1)
    end

    test "says when a line is truncated" do
      ::File.write(@log_file_path, "short\n#{"x" * (LinePage::MAX_BYTES + 1)}\n")

      get_lines(after: 6)

      assert_equal [true], response.parsed_body["lines"].map { |line| line["truncated"] }
    end

    test "the response is not stored by the browser" do
      get_lines(after: 0)

      assert_includes response.headers["Cache-Control"], "no-store"
    end

    test "answers when the inode is still the same" do
      get_lines(after: 0, inode: inode)

      assert_response :success
    end

    test "reports a file replaced by another one as rotated" do
      old_inode = inode
      ::File.rename(@log_file_path, "#{@log_file_path}.1")
      ::File.write(@log_file_path, CONTENT)

      get_lines(after: 0, inode: old_inode)

      assert_rotated
    end

    test "reports a file emptied in place as rotated" do
      old_inode = inode
      ::File.truncate(@log_file_path, 0)

      get_lines(before: CONTENT.bytesize, inode: old_inode)

      assert_rotated
    end

    test "returns bad request unless exactly one valid offset is given" do
      [{}, {before: 4, after: 4}, {before: ""}, {after: "-1"}, {after: "4x"}, {after: {nested: 1}}].each do |offsets|
        get_lines(**offsets)

        assert_response :bad_request, offsets.inspect
        assert_predicate response.parsed_body["error"], :present?
      end
    end

    test "refuses a binary file" do
      ::File.binwrite(@log_file_path, "a\x00b\n")

      get_lines(after: 0)

      assert_response :unprocessable_entity
      assert_nil response.parsed_body["lines"]
    end

    test "returns bad request when the token is missing or tampered with" do
      get "/onlylogs/lines", params: {after: 0}
      assert_response :bad_request

      get "/onlylogs/lines", params: {after: 0, log_file_path: "tampered_garbage"}
      assert_response :bad_request
    end

    test "returns forbidden for a path outside the permitted patterns" do
      get_lines("/etc/passwd", after: 0)

      assert_response :forbidden
    end

    test "returns forbidden when the authorization hook refuses the log file" do
      Onlylogs.configuration.authorize_log_file = ->(_path) { false }

      get_lines(after: 0)

      assert_response :forbidden
    end

    test "returns not found for a permitted file that no longer exists" do
      get_lines(::File.join(@temp_dir, "gone.log"), after: 0)

      assert_response :not_found
      assert_not_includes response.body, @temp_dir
    end

    test "returns not found for a file the server may not read" do
      skip "root can read every file" if Process.uid.zero?
      ::File.chmod(0o000, @log_file_path)

      get_lines(after: 0)

      assert_response :not_found
      assert_equal "Log file cannot be read", response.parsed_body["error"]
    end

    test "is basic auth protected when basic auth is enabled" do
      Onlylogs.configure do |config|
        config.disable_basic_authentication = false
        config.basic_auth_user = "user"
        config.basic_auth_password = "password"
      end

      get_lines(after: 0)

      assert_response :unauthorized
    end

    private

    def get_lines(path = @log_file_path, **params)
      get "/onlylogs/lines", params: {log_file_path: SecureFilePath.encrypt(path), **params}
    end

    def returned_lines = response.parsed_body["lines"].map { |line| line.values_at("byte_offset", "content") }

    def inode = ::File.stat(@log_file_path).ino.to_s

    def assert_rotated
      assert_response :conflict
      assert_equal "rotated", response.parsed_body["error"]
    end
  end
end
