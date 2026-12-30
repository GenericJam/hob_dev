defmodule Hob.DevServer.LocalHostTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Plug.Test

  alias Hob.DevServer.LocalHost

  property "this machine's names pass with any port, in any case" do
    check all(
            name <- member_of(["127.0.0.1", "localhost", "LocalHost", "[::1]"]),
            port <- one_of([constant(""), map(integer(0..65_535), &":#{&1}")])
          ) do
      refute refused?([name <> port])
    end
  end

  property "a local name with anything but a port around it is refused" do
    check all(
            name <- member_of(["127.0.0.1", "localhost", "[::1]"]),
            extra <- string([?a..?z, ?0..?9, ?., ?:, ?@, ?\s, ?\n], min_length: 1),
            not (extra =~ ~r/\A:\d+\z/)
          ) do
      assert refused?([name <> extra])
      assert refused?([extra <> name])
    end
  end

  test "another name is refused, and so is none or more than one" do
    assert refused?(["evil.example"])
    assert refused?(["127.0.0.1.evil.example:4050"])
    assert refused?([""])
    assert refused?([])
    assert refused?(["localhost", "localhost"])
  end

  test "an HTTP/2 request is judged by its authority" do
    refute refused?([], "127.0.0.1", :"HTTP/2")
    assert refused?([], "evil.example", :"HTTP/2")
  end

  defp refused?(hosts, authority \\ "localhost", protocol \\ :"HTTP/1.1") do
    conn = conn(:get, "/") |> put_http_protocol(protocol)
    headers = for host <- hosts, do: {"host", host}
    conn = LocalHost.call(%{conn | host: authority, req_headers: headers}, [])
    conn.halted and conn.status == 403
  end
end
