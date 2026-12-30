defmodule Hob.DevServer.LocalHost do
  @moduledoc false
  # Refuses a request addressed to any name but this machine's own (DNS rebinding: a web page
  # whose name has come to resolve to 127.0.0.1 reaches the server under that name). The port
  # doesn't matter, so that a forwarded one works.

  @behaviour Plug

  import Plug.Conn

  @local ~r/\A(127\.0\.0\.1|localhost|\[::1\])(:\d+)?\z/i

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    with [host] <- hosts(conn), true <- host =~ @local do
      conn
    else
      _not_local ->
        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(403, "Forbidden host: use 127.0.0.1, localhost or [::1]\n")
        |> halt()
    end
  end

  # HTTP/2 clients name the host in `:authority`, which Plug gives as `conn.host`.
  defp hosts(conn) do
    case {get_req_header(conn, "host"), get_http_protocol(conn)} do
      {[], :"HTTP/2"} -> [conn.host]
      {hosts, _protocol} -> hosts
    end
  end
end
