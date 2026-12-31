defmodule Mix.Tasks.Hob.Server do
  @shortdoc "Starts the Hob dev server (MCP endpoint + dashboard on 127.0.0.1:4050)"
  @moduledoc """
  Starts `Hob.DevServer`: the server an agent dials into to launch, drive and inspect
  Hob applications, with a dashboard for people.

      mix hob.server
      mix hob.server --port 4050        # default; --port 0 picks a free port
      mix hob.server --token-file PATH  # or HOB_DEV_TOKEN; random per run otherwise
      mix hob.server --open             # also open the dashboard in a browser

  It prints how to connect, for example:

      claude mcp add --transport http hob http://127.0.0.1:4050/mcp --header "Authorization: Bearer TOKEN"

  and writes the URL and token to `Hob.DevServer.connection_file/0`
  (`HOB_DEV_SERVER_FILE` or `--file` to choose). The token authenticates every
  request: MCP clients send `Authorization: Bearer TOKEN`; a browser opens the printed
  dashboard URL once. Restarting with a new token invalidates earlier links and MCP
  configurations, so give a fixed one to keep an agent's configuration working across
  restarts:

    * `--token-file PATH` is the one to prefer: a file with the token and nothing else in it,
      which only you can read (`chmod 600`)
    * `HOB_DEV_TOKEN` hides it from other users as well. Every program started from the same
      shell gets it, except the apps this server launches
    * `--token SECRET` works, but every user of the machine can read it in the list of
      processes while the server runs

  `--open` gives the browser a link with the token in it, which can show in that list too.

  The server runs until you press Ctrl+C. For an interactive shell alongside it:

      iex -S mix hob.server
  """

  use Mix.Task

  import Bitwise, only: [&&&: 2]

  @switches [
    port: :integer,
    token: :string,
    token_file: :string,
    file: :string,
    open: :boolean
  ]

  @impl Mix.Task
  def run(args) do
    {opts, _rest, _invalid} = OptionParser.parse(args, strict: @switches)

    server_opts =
      [port: opts[:port] || Hob.DevServer.default_port(), token: token(opts)]
      |> Keyword.merge(if opts[:file], do: [file: Path.expand(opts[:file])], else: [])

    case Hob.DevServer.start(server_opts) do
      {:ok, sup, info} ->
        Mix.shell().info(Hob.DevServer.instructions(info))
        if opts[:open], do: open_browser(info.dashboard_url)
        keep_running(sup)

      {:error, reason} ->
        Mix.raise(failure(reason))
    end
  end

  defp token(opts) do
    case {opts[:token], opts[:token_file]} do
      {nil, nil} -> with "" <- System.get_env("HOB_DEV_TOKEN"), do: nil
      {token, nil} -> token
      {nil, path} -> read_token!(path)
      _both -> Mix.raise("--token and --token-file both name the token: give one of them")
    end
  end

  defp read_token!(path) do
    token =
      case File.read(path) do
        {:ok, text} -> String.replace(text, ~r/\r?\n\z/, "")
        {:error, reason} -> Mix.raise("can't read #{path}: #{:file.format_error(reason)}")
      end

    unless token =~ ~r/\A[!-~]+\z/,
      do: Mix.raise("#{path} has to have the token in it, without spaces, and nothing else")

    warn_if_shared(path)
    token
  end

  # Windows has no modes: its access lists aren't looked at.
  defp warn_if_shared(path) do
    if not match?({:win32, _}, :os.type()) and (File.stat!(path).mode &&& 0o077) != 0,
      do:
        Mix.shell().error(
          "Other users may be able to read the token in #{path}. This changes that: chmod 600 " <>
            "'#{String.replace(path, "'", "'\\''")}'"
        )
  end

  defp failure(:bandit_missing) do
    """
    mix hob.server needs Bandit, its HTTP server, which hob_dev leaves to the app.
    Add it to your mix.exs deps and run mix deps.get:

        {:bandit, "~> 1.5", only: :dev}
    """
  end

  defp failure(reason), do: "Hob dev server didn't start: #{inspect(reason)}"

  defp keep_running(sup) do
    if IEx.started?() do
      # Survive this task process returning to the shell.
      Process.unlink(sup)
    else
      Mix.shell().info("Press Ctrl+C to stop.")
      Process.sleep(:infinity)
    end
  end

  defp open_browser(url) do
    {command, args} =
      case :os.type() do
        {:unix, :darwin} -> {"open", [url]}
        {:unix, _} -> {"xdg-open", [url]}
        {:win32, _} -> {"cmd", ["/c", "start", "", url]}
      end

    System.cmd(command, args, stderr_to_stdout: true)
  end
end
