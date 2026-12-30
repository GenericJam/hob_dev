defmodule Hob.DevServer.LocalHost do
  @moduledoc false
  # The one rule for whom the server answers: every host a request names, as its address or as
  # the page it comes from, is this machine. That stops a web page whose name has come to resolve
  # to 127.0.0.1 (DNS rebinding), and pages from elsewhere. The port doesn't matter, so that a
  # forwarded one works.
  #
  # The text is matched whole and not parsed first: parsers disagree on what is the host in
  # `http://localhost, http://evil.example` or `http://evil.example@localhost`.

  @behaviour Plug

  import Plug.Conn

  @authority ~r/\A(?:127\.0\.0\.1|localhost|\[::1\])(?::(\d{1,5}))?\z/i
  @scheme ~r/\Ahttps?:\/\//i

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    if local_hosts?(conn) and Enum.all?(get_req_header(conn, "origin"), &local_origin?/1) do
      conn
    else
      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(403, "Forbidden: Host and Origin must be 127.0.0.1, localhost or [::1]\n")
      |> halt()
    end
  end

  # `conn.host` isn't always the Host header: HTTP/2 has `:authority`, and the target of an
  # HTTP/1.1 request can name a host of its own (`GET http://localhost/ HTTP/1.1`).
  defp local_hosts?(conn) do
    case get_req_header(conn, "host") do
      [_, _ | _] -> false
      hosts -> Enum.all?([conn.host | hosts], &local?/1)
    end
  end

  defp local_origin?(origin) do
    case Regex.split(@scheme, origin, parts: 2) do
      ["", authority] -> local?(authority)
      _no_scheme -> false
    end
  end

  defp local?(authority) do
    case Regex.run(@authority, authority, capture: :all_but_first) do
      nil -> false
      [] -> true
      [port] -> String.to_integer(port) <= 65_535
    end
  end
end
