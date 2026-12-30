defmodule Hob.DevServer.LocalHostTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Plug.Test

  alias Hob.DevServer.LocalHost

  @local ["127.0.0.1", "localhost", "[::1]"]

  property "this machine's names pass with any port, in any case, as Host and as Origin" do
    check all(
            name <- member_of(@local ++ ["LocalHost", "LOCALHOST"]),
            port <- one_of([constant(""), map(integer(0..65_535), &":#{&1}")]),
            scheme <- member_of(["http://", "https://", "HTTP://"])
          ) do
      assert allowed?(host: name <> port, origins: [scheme <> name <> port])
    end
  end

  property "no Origin is let in that a browser or a URI parser could read as another host" do
    check all(text <- awkward(), max_runs: 2_000) do
      for origin <- [text, "http://" <> text], allowed?(origins: [origin]) do
        assert readings(origin) == [], "let in #{inspect(origin)}"
      end
    end
  end

  property "no Host is let in that a browser or a URI parser could read as another host" do
    check all(text <- awkward(), max_runs: 2_000) do
      if allowed?(host: text), do: assert(readings("http://" <> text) == [])
      if allowed?(authority: text), do: assert(readings("http://" <> text) == [])
    end
  end

  test "origins that parsers read differently are refused" do
    for origin <- [
          "http://localhost, http://evil.example",
          "http://localhost,http://localhost",
          "http://evil.example@localhost",
          "http://localhost@evil.example",
          "http://localhost\\@evil.example",
          "http://localhost/",
          "http://localhost\n",
          "http://localhost:",
          "http://localhost:65536",
          "http://localhost.",
          "http://127.0.0.1.evil.example",
          "http://http://localhost",
          "evil://localhost",
          "//localhost",
          "localhost",
          "null",
          ""
        ] do
      refute allowed?(origins: [origin]), "let in #{inspect(origin)}"
    end
  end

  test "every host a request names has to be local" do
    assert allowed?(host: "localhost:1", authority: "127.0.0.1", origins: ["http://[::1]"])
    refute allowed?(host: "evil.example")
    refute allowed?(authority: "evil.example")
    refute allowed?(authority: "")
    refute allowed?(origins: ["http://localhost", "http://evil.example"])
    refute allowed?(origins: ["http://evil.example", "http://localhost"])
  end

  test "an HTTP/2 request has no Host header; more than one is refused" do
    assert allowed?(hosts: [])
    refute allowed?(hosts: [], authority: "evil.example")
    refute allowed?(hosts: ["localhost", "localhost"])
  end

  # Local names with what could change their meaning before, between and after them.
  defp awkward do
    piece =
      frequency([
        {6, member_of(@local)},
        {2, member_of(["evil.example", "evil", "LOCALHOST", "::1", "127.0.0.2", "[", "]"])},
        {3, member_of([":", ":80", ":65536", "@", ",", ", ", ".", "/", "\\", "?", "#", "%00"])},
        {1, member_of(["http://", "https://", "evil://", "//", "javascript:"])},
        {1, member_of([" ", "\t", "\r", "\n", "\0", "\u3002", "\u212A", "\uFF0E", <<255>>])}
      ])

    piece |> list_of(max_length: 4) |> map(&Enum.join/1)
  end

  # What is wrong with an origin, by three readings that share nothing with the code tested.
  defp readings(origin) do
    Enum.reject(
      [browser: browser(origin), uri: uri(origin), uri_string: uri_string(origin)],
      fn {_reader, reading} -> reading == :local end
    )
  end

  # The URL standard: tabs and line ends vanish, `\` is `/`, and the host is what follows the last
  # `@` of the authority. Any of these, or something after the authority, is no plain origin.
  defp browser(origin) do
    url = origin |> String.replace(["\t", "\r", "\n"], "") |> String.replace("\\", "/")

    case String.split(url, ["://", "/", "?", "#", "@"]) do
      [scheme, authority] when url == origin ->
        same(scheme, String.replace(authority, ~r/:\d*\z/, ""))

      parts ->
        parts
    end
  end

  defp uri(origin) do
    case URI.new(origin) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil, path: nil, query: nil, fragment: nil}} ->
        same(scheme, host)

      other ->
        other
    end
  end

  defp uri_string(origin) do
    case :uri_string.parse(origin) do
      %{scheme: scheme, host: host, path: ""} = parts when not is_map_key(parts, :userinfo) ->
        same(scheme, host)

      other ->
        other
    end
  end

  defp same(scheme, host) do
    if String.downcase(scheme) in ["http", "https"] and
         String.downcase(host) in ["127.0.0.1", "localhost", "::1", "[::1]"],
       do: :local,
       else: {scheme, host}
  end

  # A request that is local but for what `named` says. Bandit gives the authority without a port.
  defp allowed?(named) do
    hosts = Keyword.get(named, :hosts, [Keyword.get(named, :host, "localhost")])
    origins = Keyword.get(named, :origins, [])
    headers = Enum.map(hosts, &{"host", &1}) ++ Enum.map(origins, &{"origin", &1})
    conn = %{conn(:get, "/") | host: Keyword.get(named, :authority, "localhost")}
    conn = LocalHost.call(%{conn | req_headers: headers}, [])

    if conn.halted, do: assert(conn.status == 403)
    not conn.halted
  end
end
