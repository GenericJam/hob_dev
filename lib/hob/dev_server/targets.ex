defmodule Hob.DevServer.Targets do
  @moduledoc false
  # The app a command-line task (`mix hob.smoke`, `mix hob.record`, `mix hob.monkey`)
  # drives: launched under the launcher, or one already running found by its endpoint. A
  # target is `%{handle:, endpoint:, launched:, timeout:}`.

  alias Hob.DevServer.Launcher
  alias Hob.DevServer.Launcher.Crash
  alias Hob.DevServer.Launcher.Output
  alias Hob.Inspector.Client

  # Of the lines the launcher keeps, those shown.
  @kept_lines 10_000
  @tail_lines 40

  # Runs the command in the background and stops it (SIGTERM) when stdin reaches its end,
  # which happens when this VM goes away however it ends; otherwise exits as it does.
  # (A background job's stdin is /dev/null unless redirected: hence fd 3.)
  @tie """
  exec 3<&0
  "$@" </dev/null 3<&- &
  app=$!
  (cat <&3; kill -TERM "$app") >/dev/null 2>&1 &
  exec 3<&-
  watcher=$!
  wait "$app"
  status=$?
  kill "$watcher" 2>/dev/null
  exit "$status"
  """

  @doc "Starts the launcher (and the PubSub it reports on) for a task; returns the supervisor."
  @spec start_launcher() :: pid()
  def start_launcher do
    {:ok, _} = Application.ensure_all_started(:phoenix_pubsub)

    {:ok, sup} =
      Supervisor.start_link([{Phoenix.PubSub, name: Hob.DevServer.PubSub}, Launcher],
        strategy: :one_for_one
      )

    sup
  end

  @doc """
  Launches the app as `handle`: `:command` (default `mix run --no-halt`), `:cwd`, `:env`
  (a map), `:headless`, `:timeout` (ms to wait for its endpoint, default 120000), `:secrets` (texts
  to mask in the app's output, which an error has).
  """
  @spec launch(String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def launch(handle, opts) do
    timeout = opts[:timeout] || 120_000
    secrets = opts[:secrets] || []

    spec = %{
      "command" => opts[:command] || Launcher.default_command(),
      "cwd" => opts[:cwd],
      "env" => opts[:env] || %{},
      "headless" => opts[:headless] == true,
      "name" => handle,
      "timeout" => timeout
    }

    case Launcher.launch(spec, secrets) do
      {:ok, %{status: :running}} ->
        {:ok, %{handle: handle, endpoint: endpoint!(handle), launched: true, timeout: timeout}}

      {:ok, %{status: status}} ->
        tail = output_tail(handle, secrets)
        Launcher.stop(handle)
        {:error, Enum.join(["the app is still #{status} after #{timeout} ms:" | tail], "\n")}

      {:error, message} ->
        {:error, "the app didn't start: " <> message}
    end
  end

  @doc """
  `command` (a string split like a shell would, or a list) wrapped so the app it starts
  is stopped when this VM exits, even abruptly (Ctrl-C at the break prompt, a kill): the
  app is signalled once the launcher's end of its standard input closes. On Windows,
  where Ctrl-C reaches the whole console anyway, the command is left as it is.
  """
  @spec tied_to_this_vm(String.t() | [String.t()]) :: String.t() | [String.t()]
  def tied_to_this_vm(command) do
    case :os.type() do
      {:win32, _} -> command
      _unix -> ["sh", "-c", @tie, "hob-app" | argv(command)]
    end
  end

  defp argv(command) when is_binary(command), do: OptionParser.split(command)
  defp argv(command) when is_list(command), do: command

  @doc "An app already running with `HOB_INSPECT=1`: `file:` its endpoint file, or `app:`."
  @spec attach(keyword()) :: {:ok, map()} | {:error, String.t()}
  def attach(how) do
    with {:ok, endpoint} <- Client.endpoint(how),
         do: {:ok, %{handle: nil, endpoint: endpoint, launched: false, timeout: nil}}
  end

  @doc "The launched app's endpoint."
  @spec endpoint!(String.t()) :: map()
  def endpoint!(handle) do
    {:ok, %{endpoint_file: file}} = Launcher.info(handle)
    {:ok, endpoint} = Client.endpoint(file: file)
    endpoint
  end

  @doc """
  The target as it runs now: a launched app restarted since (by another process, a
  parallel job's) with its new endpoint; one that isn't running, or an attached one, as
  it is.
  """
  @spec current(map()) :: map()
  def current(%{launched: true, handle: handle} = target) do
    with {:ok, %{status: :running, endpoint_file: file}} <- Launcher.info(handle),
         {:ok, endpoint} <- Client.endpoint(file: file) do
      %{target | endpoint: endpoint}
    else
      _stopped -> target
    end
  end

  def current(attached), do: attached

  @doc "Whether a launched app still runs (an attached one is assumed to)."
  @spec running?(map()) :: boolean()
  def running?(%{launched: false}), do: true
  def running?(%{handle: handle}), do: match?({:ok, %{status: :running}}, Launcher.info(handle))

  @doc """
  Whether a launched app has stopped, given up to `ms` milliseconds for the launcher to
  see it exit: one that can't be reached may be on its way out. An attached app is
  assumed to run.
  """
  @spec exited_within?(map(), non_neg_integer()) :: boolean()
  def exited_within?(%{launched: false}, _ms), do: false

  def exited_within?(target, ms) do
    cond do
      not running?(target) -> true
      ms <= 0 -> false
      true -> then(Process.sleep(100), fn :ok -> exited_within?(target, ms - 100) end)
    end
  end

  @doc """
  What there is to say about a launched app that stopped: how it exited, the crash details
  the launcher gathered, and its last output, with `secrets` masked in both.
  """
  @spec exit_report(String.t(), [String.t()]) :: [String.t()]
  def exit_report(handle, secrets \\ []) do
    case Launcher.info(handle) do
      {:ok, info} ->
        status = ["the app #{info.status}" <> exit_status(info[:exit_status])]
        tail = Enum.map(output_tail(handle, secrets), &("  " <> &1))
        status ++ crash_lines(info[:crash], secrets) ++ ["last output:" | tail]

      {:error, message} ->
        [message]
    end
  end

  defp exit_status(nil), do: ""
  defp exit_status(status), do: " (exit status #{status})"

  defp crash_lines(nil, _secrets), do: []
  defp crash_lines(crash, secrets), do: crash |> Crash.lines() |> Output.mask(secrets)

  # The launched app's last lines of output.
  defp output_tail(handle, secrets) do
    case Launcher.output(handle, nil, @kept_lines) do
      {:ok, %{lines: lines}} -> Output.tail(lines, @tail_lines, secrets)
      {:error, _} -> []
    end
  end

  @doc "Starts a launched app again (same command); the target with its new endpoint."
  @spec restart(map()) :: {:ok, map()} | {:error, String.t()}
  def restart(%{launched: true} = target) do
    case Launcher.restart(target.handle, target.timeout) do
      {:ok, %{status: :running}} -> {:ok, %{target | endpoint: endpoint!(target.handle)}}
      {:ok, %{status: status}} -> {:error, "the app is #{status} after restarting"}
      {:error, message} -> {:error, message}
    end
  end

  @doc "Stops a launched app; leaves an attached one running."
  @spec stop(map()) :: :ok
  def stop(%{launched: true, handle: handle}) do
    Launcher.stop(handle)
    :ok
  end

  def stop(_attached), do: :ok

  @doc "`KEY=VALUE` as a pair, or raises."
  @spec env_pair!(String.t()) :: {String.t(), String.t()}
  def env_pair!(pair) do
    case String.split(pair, "=", parts: 2) do
      [key, value] when key != "" -> {key, value}
      _ -> Mix.raise("--env takes KEY=VALUE, not #{inspect(pair)}")
    end
  end
end
