# frozen_string_literal: true

# Logs the errors that no other middleware handled, then raises them again: the response stays
# whatever the web server makes of them.
#
# Rails only logs errors raised below ActionDispatch::DebugExceptions. One raised above it, such as a
# malformed multipart body that Rack::MethodOverride fails to parse, goes straight up to the web
# server, which at best prints it to stderr:
#
#   [unhandled_error] error=Rack::Multipart::BoundaryTooLongError method=POST path=/letters message="..."
#
# Turned on with ONLYLOGS_UNHANDLED_ERRORS=true (also 1, yes or on).
module Onlylogs
  class UnhandledErrorLogger
    TRUTHY = %w[true 1 yes on].freeze

    def self.enabled?(value = ENV["ONLYLOGS_UNHANDLED_ERRORS"])
      TRUTHY.include?(value.to_s.strip.downcase)
    end

    def initialize(app)
      @app = app
    end

    def call(env)
      @app.call(env)
    rescue => error
      Rails.logger&.error(message(error, env))
      raise
    end

    private

    BACKTRACE_LINES = 10

    # The path goes without its query string, which can hold secrets that no parameter filter has seen
    # yet. The backtrace is not cleaned: these errors come from gems, so nothing would be left of it.
    def message(error, env)
      summary = "[unhandled_error] error=#{error.class.name} method=#{env["REQUEST_METHOD"]} " \
        "path=#{env["PATH_INFO"]} message=#{error.message.inspect}"
      [summary, *error.backtrace&.first(BACKTRACE_LINES)].join("\n")
    end
  end
end
