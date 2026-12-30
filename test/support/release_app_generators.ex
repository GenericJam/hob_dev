defmodule HobDev.TestSupport.ReleaseAppGenerators do
  @moduledoc false

  import StreamData

  alias HobDev.Release.App

  # What means something to cmd.exe, PowerShell, Inno Setup, Pascal, XML or the file system.
  @awkward ~w({ } {{ }} {# {#emit # ; " "" ' '' ’ “ & && ^ % %PATH% ! $ ` < > ]]> &amp; / \\ : * ? | . .. ~ =) ++
             ["{app}", "\\ ", "CON", "nul.txt", "é", "日本", "😀", " "]

  @doc "One line of text somebody could call an app or a company."
  @spec text() :: StreamData.t(String.t())
  def text do
    [member_of(@awkward), string(:alphanumeric, max_length: 4), string(:printable, length: 1)]
    |> one_of()
    |> list_of(min_length: 1, max_length: 12)
    |> map(&Enum.join/1)
    |> filter(&(String.trim(&1) != "" and not (&1 =~ ~r/[\p{Cc}\p{Zl}\p{Zp}]/u)))
  end

  @spec otp_app() :: StreamData.t(String.t())
  def otp_app do
    {string(?a..?z, length: 1), string([?a..?z, ?0..?9, ?_], min_length: 3, max_length: 20)}
    |> map(fn {first, rest} -> first <> rest end)
    # com1 and lpt1 are the only reserved names this long.
    |> filter(&(not String.match?(&1, ~r/\A(com|lpt)[1-9]\z/)))
  end

  @spec identifier() :: StreamData.t(String.t())
  def identifier do
    string([?a..?z, ?0..?9], min_length: 1, max_length: 12)
    |> list_of(min_length: 2, max_length: 4)
    |> map(&Enum.join(&1, "."))
  end

  @spec version() :: StreamData.t(String.t())
  def version do
    number = one_of([integer(0..20), integer(0..65_535)])

    map(
      {number, number, number, member_of(["", "-rc.1", "-alpha.2+build.99", "+abc123"])},
      fn {major, minor, patch, rest} -> "#{major}.#{minor}.#{patch}#{rest}" end
    )
  end

  @spec app() :: StreamData.t(App.t())
  def app do
    [name: text(), publisher: text(), otp_app: otp_app(), identifier: identifier()]
    |> Keyword.merge(version: version(), description: string(:printable, max_length: 40))
    |> Keyword.merge(release_dir: constant("rel"), icons_dir: constant("icons"))
    |> fixed_map()
    |> map(&struct!(App, &1))
  end
end
