# frozen_string_literal: true

module Onlylogs
  module LogLineRenderer
    def self.render(log_line, byte_offset: nil, show_expand_button: false)
      {
        content: FilePathParser.parse(AnsiColorParser.parse(ERB::Util.html_escape(log_line))),
        byte_offset: byte_offset,
        show_expand_button: show_expand_button
      }
    end
  end
end
