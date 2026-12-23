# frozen_string_literal: true

module Onlylogs
  class LinesController < ViewerController
    include LogFileScoped

    rescue_from(Errno::ENOENT) { render_error("Log file not found", :not_found) }
    rescue_from(Errno::EACCES) { render_error("Log file cannot be read", :not_found) }

    def index
      no_store

      return render_error("Give either 'before' or 'after' as a byte offset", :bad_request) unless valid_offset?

      page = params.key?(:before) ? @log_file.page_before(offset) : @log_file.page_after(offset)

      return render_error("rotated", :conflict) if rotated?(page)
      return render_error("File is not a text file", :unprocessable_entity) unless page.file_size.zero? || @log_file.text_file?

      render json: {
        lines: page.lines.map { |line|
          LogLineRenderer.render(line.text, byte_offset: line.offset).merge(truncated: line.truncated)
        },
        start_offset: page.start_offset,
        end_offset: page.end_offset,
        file_size: page.file_size,
        inode: page.inode.to_s
      }
    end

    private

    def valid_offset?
      (params.key?(:before) ^ params.key?(:after)) && offset_param.match?(/\A\d+\z/)
    end

    def offset = offset_param.to_i

    def offset_param = (params[:before] || params[:after]).to_s

    def rotated?(page)
      (params[:inode].present? && params[:inode] != page.inode.to_s) || offset > page.file_size
    end
  end
end
