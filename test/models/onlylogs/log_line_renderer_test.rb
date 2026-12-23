require "test_helper"

class Onlylogs::LogLineRendererTest < ActiveSupport::TestCase
  test "carries the byte offset and the expand button" do
    line = Onlylogs::LogLineRenderer.render("test log line", byte_offset: 1000, show_expand_button: true)

    assert_equal({content: "test log line", byte_offset: 1000, show_expand_button: true}, line)
  end

  test "has no byte offset and no expand button by default" do
    line = Onlylogs::LogLineRenderer.render("test log line")

    assert_equal({content: "test log line", byte_offset: nil, show_expand_button: false}, line)
  end

  test "escapes HTML in the log line but keeps the markup for ANSI colors" do
    content = Onlylogs::LogLineRenderer.render("\e[31m<script>alert(1)</script>\e[0m")[:content]

    assert_includes content, "&lt;script&gt;alert(1)&lt;/script&gt;"
    assert_not_includes content, "<script>"
    assert_match(/<span[^>]*log-red/, content)
  end
end
