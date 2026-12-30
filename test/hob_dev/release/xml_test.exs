defmodule HobDev.Release.XMLTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import HobDev.Release.TestSupport

  alias HobDev.Release.XML

  setup_all do
    Mix.ensure_application!(:xmerl)
    :ok
  end

  property "any text comes back from an element and an attribute, less what XML can't hold" do
    check all(text <- one_of([awkward_text(), one_line_text()])) do
      # xmerl reads a line ending of two characters in an attribute as two spaces, not one.
      text = String.replace(text, "\r", "")
      escaped = XML.escape(text)
      root = read_xml!(~s(<a b="#{escaped}">#{escaped}</a>))
      expected = representable(text)

      assert root |> xml_values("/a/text()") |> Enum.join() == expected
      # In an attribute a parser reads every kind of white space as a space.
      assert xml_values(root, "/a/@b") == [String.replace(expected, ["\t", "\n"], " ")]
    end
  end

  test "escapes what would end a text or an attribute" do
    assert XML.escape(~s(R&D <"x">)) == "R&amp;D &lt;&quot;x&quot;&gt;"
    assert XML.escape("a\0b\uFFFFc" <> <<0xFF>>) == "abc"
  end

  test "what is left out may have stood between the two characters of a line ending" do
    root = read_xml!("<a>" <> XML.escape("a\r\0\nb") <> "</a>")
    assert xml_values(root, "/a/text()") == ["a\nb"]
    assert representable("a\r\0\nb") == "a\nb"
  end
end
