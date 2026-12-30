defmodule Hob.DevServer.Router do
  @moduledoc false

  use Phoenix.Router, helpers: false
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers)
    plug(:put_root_layout, html: {Hob.DevServer.Layouts, :root})
  end

  forward("/stream", Hob.DevServer.FrameStream)
  forward("/traces", Hob.DevServer.TraceFiles)

  scope "/" do
    pipe_through(:browser)
    live("/", Hob.DevServer.DashboardLive)
  end
end
