defmodule Hob.DevServer.Endpoint do
  @moduledoc false

  use Phoenix.Endpoint, otp_app: :hob_dev

  socket("/live", Hob.DevServer.LiveSocket,
    websocket: [connect_info: [session: {__MODULE__, :session_options, []}]]
  )

  # Not a plug: Phoenix dispatches sockets before the first of them.
  @impl Plug
  def call(conn, opts) do
    case Hob.DevServer.LocalHost.call(conn, []) do
      %{halted: true} = refused -> refused
      conn -> super(conn, opts)
    end
  end

  # The MCP endpoint authenticates with its bearer token and reads its own body.
  plug(Hob.DevServer.MCP.Plug)

  plug(Plug.RequestId)
  plug(:session)

  # Everything below, static assets included, needs the run's access token.
  plug(Hob.DevServer.Auth)

  plug(Plug.Static, at: "/assets/phoenix", from: {:phoenix, "priv/static"}, gzip: false)
  plug(Plug.Static, at: "/assets/plv", from: {:phoenix_live_view, "priv/static"}, gzip: false)

  plug(Hob.DevServer.Router)

  @doc false
  # The cookie is signed with the per-run `secret_key_base`. Browsers share cookies
  # across ports, so the key carries the port.
  @spec session_options() :: keyword()
  def session_options do
    [store: :cookie, key: "_hob_dev_#{config(:http)[:port]}", signing_salt: "hob_dev"]
  end

  defp session(conn, _opts), do: Plug.Session.call(conn, Plug.Session.init(session_options()))
end
