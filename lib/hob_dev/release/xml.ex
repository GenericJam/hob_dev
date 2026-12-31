defmodule HobDev.Release.XML do
  @moduledoc """
  What is needed to write XML: macOS property lists, the MSIX manifest and the JUnit report of
  `mix hob.smoke`.
  """

  @doc """
  `text` for the inside of an element or of an attribute in double quotes. Characters XML can't
  hold at all, even escaped, are left out.
  """
  @spec escape(String.t()) :: String.t()
  def escape(text) do
    text
    |> String.replace_invalid("")
    |> String.replace(
      ~r/[^\x{9}\x{A}\x{D}\x{20}-\x{D7FF}\x{E000}-\x{FFFD}\x{10000}-\x{10FFFF}]/u,
      ""
    )
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
  end
end
