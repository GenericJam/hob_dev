defmodule Hob.TestSupport.DevServer.Case do
  @moduledoc false
  # Starts the dev server's PubSub and launcher (no HTTP listener) for a test.

  use ExUnit.CaseTemplate

  using do
    quote do
      import Hob.TestSupport.DevServer.Case
    end
  end

  setup do
    start_supervised!({Phoenix.PubSub, name: Hob.DevServer.PubSub})
    start_supervised!(Hob.DevServer.Launcher)
    :ok
  end
end
