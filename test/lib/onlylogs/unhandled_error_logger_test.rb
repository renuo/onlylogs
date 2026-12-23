# frozen_string_literal: true

require "test_helper"
require "open3"

module Onlylogs
  class UnhandledErrorLoggerTest < ActiveSupport::TestCase
    setup do
      @output = StringIO.new
      @previous_logger = Rails.logger
      Rails.logger = ActiveSupport::Logger.new(@output)
    end

    teardown { Rails.logger = @previous_logger }

    test "logs a malformed multipart body and raises the error again" do
      app = UnhandledErrorLogger.new(Rack::MethodOverride.new(->(_env) { [200, {}, []] }))
      env = Rack::MockRequest.env_for("/letters?token=secret", :method => "POST", :input => "x",
        "CONTENT_TYPE" => "multipart/form-data; boundary=#{"a" * 100}")

      assert_raises(Rack::Multipart::BoundaryTooLongError) { app.call(env) }

      summary, *backtrace = @output.string.lines(chomp: true)
      assert_match(/\A\[unhandled_error\] error=Rack::Multipart::BoundaryTooLongError method=POST path=\/letters message="/,
        summary)
      assert_equal 10, backtrace.size
      assert_match "multipart", backtrace.first
      assert_no_match "secret", @output.string
    end

    test "keeps a message with line breaks on one line" do
      app = UnhandledErrorLogger.new(->(_env) { raise ArgumentError, "first\nsecond" })

      assert_raises(ArgumentError) { app.call(Rack::MockRequest.env_for("/")) }

      assert_match 'error=ArgumentError method=GET path=/ message="first\nsecond"', @output.string.lines.first
    end

    test "returns the response and logs nothing without an error" do
      response = [200, {}, ["ok"]]

      assert_same response, UnhandledErrorLogger.new(->(_env) { response }).call(Rack::MockRequest.env_for("/"))
      assert_empty @output.string
    end

    test "is turned on with a truthy value" do
      assert UnhandledErrorLogger.enabled?("true")
      assert UnhandledErrorLogger.enabled?(" ON ")
      assert_not UnhandledErrorLogger.enabled?(nil)
      assert_not UnhandledErrorLogger.enabled?("false")
    end

    test "sits above the middleware the app itself puts first" do
      assert_equal %w[Onlylogs::UnhandledErrorLogger Rack::Head], first_middleware("true")
    end

    test "is not in the stack unless turned on" do
      assert_equal "Rack::Head", first_middleware(nil).first
    end

    # One process can only boot one Rails app, so the stack is read in another one.
    def first_middleware(enabled)
      application = ::File.expand_path("../../minimal_app/config/application", __dir__)
      code = <<~RUBY
        require #{application.dump}
        app = Rails.application
        app.class.initializer("app.middleware", before: :load_config_initializers) do
          app.config.middleware.insert_before 0, Rack::Head
        end
        app.initialize!
        puts "stack=" + app.middleware.first(2).map(&:name).join(",")
      RUBY
      output, status = Open3.capture2e(
        {"ONLYLOGS_DRAIN_URL" => nil, "ONLYLOGS_UNHANDLED_ERRORS" => enabled}, RbConfig.ruby, "-e", code
      )

      assert status.success?, output
      output[/^stack=(.*)$/, 1].split(",")
    end
  end
end
