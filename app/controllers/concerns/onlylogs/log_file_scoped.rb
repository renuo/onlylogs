# frozen_string_literal: true

module Onlylogs
  module LogFileScoped
    extend ActiveSupport::Concern

    included do
      before_action :set_log_file

      rescue_from(Onlylogs::Error) { render_error("Log file not found", :not_found) }
      rescue_from(ForbiddenPathError) { |e| render_error(e.message, :forbidden) }
      rescue_from(SecureFilePath::SecurityError) { |e| render_error(e.message, :bad_request) }
    end

    private

    def set_log_file
      path = SecureFilePath.decrypt(params.require(:log_file_path))

      unless Onlylogs.file_path_permitted?(path) && Onlylogs.log_file_authorized?(self, path)
        raise ForbiddenPathError, "Access denied to this log file"
      end

      @log_file = File.new(path)
    end

    def render_error(message, status)
      render json: {error: message}, status: status
    end
  end
end
