defmodule HobDev.Host do
  @moduledoc """
  Takes modules from a paired development machine and loads them into the VM it runs in.

  It runs code it is sent, so what matters first is who can send it any:

  - It listens on loopback and refuses every other address. How a target decides whom to trust across
    a network isn't settled; `decisions/2026-12-30-pushing-to-other-machines.md` has the choices.
  - Both sides of a connection show a key (TLS 1.3). A key this host doesn't know is refused in the
    handshake, unless a pairing is open. Then it may send one message of at most 128 bytes, asking
    to be paired (`HobDev.Host.Trust`).
  - At most 16 connections are open at a time, and one has 10 seconds to show that it is trusted
    (`HobDev.Host.Connection`).

  A trusted machine can run any code here, as the user this program runs as. What is checked after
  that is for its own good: the versions, and the whole push before any of it is loaded
  (`HobDev.Host.Loader`).

  Pushes are taken one at a time. What was pushed is in the VM's memory only and is gone when it stops.
  """

  use GenServer

  alias HobDev.Host.{Connection, Loader, Trust}
  alias HobDev.Push.{Identity, PairingCode, Version}

  @connections 16
  @time_to_authenticate 10_000
  @send_timeout 30_000

  # Large enough for a handshake with certificates of the kind used here, which are under 300 bytes.
  @max_handshake 16 * 1024

  @type option ::
          {:dir, Path.t()}
          | {:ip, :inet.ip_address()}
          | {:port, :inet.port_number()}
          | {:native, Version.native()}
          | {:time_to_authenticate, pos_integer()}

  @doc """
  Starts the host.

  - `:dir` (required): the directory for its key and the keys it trusts. Both files are made when
    needed. If one is damaged the host doesn't start.
  - `:ip`: the loopback address to listen on, `{127, 0, 0, 1}` if not given.
  - `:port`: the port; any free one if not given.
  - `:native`: the native library the app on this machine was built with.
  - `:time_to_authenticate`: how long a caller has to show that it is trusted, in milliseconds.
  """
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(options), do: GenServer.start_link(__MODULE__, options)

  @doc "The port the host listens on."
  @spec port(GenServer.server()) :: :inet.port_number()
  def port(host), do: GenServer.call(host, :port)

  @doc """
  Lets one machine pair for the next five minutes, and returns the code it needs.

  Whoever has the code can run code on this machine, so it is for the person at the screen.
  """
  @spec open_pairing(GenServer.server()) :: String.t()
  def open_pairing(host), do: GenServer.call(host, :open_pairing)

  @doc "The machines this host takes code from: their fingerprints, and the names they gave."
  @spec peers(GenServer.server()) :: %{String.t() => String.t()}
  def peers(host), do: GenServer.call(host, :peers)

  @doc """
  Stops taking code from a machine, also on a connection it has open. An error means that this
  couldn't be written down, and holds only until the host stops.
  """
  @spec forget(GenServer.server(), String.t()) :: :ok | {:error, File.posix()}
  def forget(host, fingerprint), do: GenServer.call(host, {:forget, fingerprint})

  @impl GenServer
  def init(options) do
    options =
      Keyword.validate!(options, [
        :dir,
        :native,
        ip: {127, 0, 0, 1},
        port: 0,
        time_to_authenticate: @time_to_authenticate
      ])

    # hob_dev is a dependency with `runtime: false`, so its applications may not be running.
    {:ok, _started} = Application.ensure_all_started(:ssl)
    Process.flag(:trap_exit, true)
    dir = Keyword.fetch!(options, :dir)
    trust_path = Path.join(dir, "trusted.json")
    table = :ets.new(__MODULE__, [:protected, read_concurrency: true])

    with :ok <- check_loopback(options[:ip]),
         {:ok, identity} <- Identity.load_or_create(Path.join(dir, "identity.json")),
         {:ok, trust} <- Trust.load(trust_path),
         {:ok, listener, port} <- listen(options[:ip], options[:port], identity, table) do
      Trust.publish(trust, table)

      connection = %Connection{
        host: self(),
        listener: listener,
        trust: table,
        version: Version.current(options[:native]),
        time_to_authenticate: options[:time_to_authenticate]
      }

      {:ok,
       %{
         address: {options[:ip], port},
         identity: identity,
         trust: trust,
         trust_path: trust_path,
         manifest: %{},
         connection: connection,
         connections: MapSet.new(1..@connections, fn _nth -> start_connection(connection) end)
       }}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  # Until it is decided how a target trusts a machine across a network, there is deliberately no way
  # to open the port to one. Don't add an option for it without that decision.
  defp check_loopback({127, _, _, _}), do: :ok
  defp check_loopback({0, 0, 0, 0, 0, 0, 0, 1}), do: :ok
  defp check_loopback(address), do: {:error, {:not_loopback, address}}

  defp listen(ip, port, identity, table) do
    trusted? = &(Trust.role(table, &1, now()) != :unknown)

    options =
      Identity.tls_options(identity, trusted?) ++
        [
          :binary,
          ip: ip,
          active: false,
          nodelay: true,
          reuseaddr: true,
          fail_if_no_peer_cert: true,
          max_handshake_size: @max_handshake,
          send_timeout: @send_timeout,
          send_timeout_close: true
        ]

    # The address is matched, so that what the system did is checked and not only what was asked.
    with {:ok, listener} <- :ssl.listen(port, options),
         {:ok, {^ip, port}} <- :ssl.sockname(listener),
         do: {:ok, listener, port}
  end

  defp start_connection(connection) do
    {:ok, pid} = Connection.start_link(connection)
    pid
  end

  @impl GenServer
  def handle_call(:port, _from, %{address: {_ip, port}} = state), do: {:reply, port, state}
  def handle_call(:peers, _from, state), do: {:reply, state.trust.peers, state}

  def handle_call(:open_pairing, _from, %{address: {ip, port}} = state) do
    {secret, trust} = Trust.open_pairing(state.trust, now())
    fingerprint = state.identity.fingerprint
    code = %{address: ip, port: port, fingerprint: fingerprint, secret: secret}
    {:reply, PairingCode.encode(code), put_trust(state, trust)}
  end

  def handle_call({:forget, fingerprint}, _from, state) do
    trust = Trust.forget(state.trust, fingerprint)
    {:reply, Trust.save(trust, state.trust_path), put_trust(state, trust)}
  end

  def handle_call({:pair, request}, _from, state) do
    case Trust.pair(state.trust, state.identity.fingerprint, request, now()) do
      {:ok, trust} -> save_pairing(state, trust)
      {{:error, text}, trust} -> {:reply, {:error, text}, put_trust(state, trust)}
    end
  end

  # Asked here and not in the connection's process, so that nothing is taken from a machine once
  # `forget/2` has returned.
  def handle_call({:request, fingerprint, request}, _from, state) do
    if is_map_key(state.trust.peers, fingerprint),
      do: answer(request, state),
      else: {:reply, :not_trusted, state}
  end

  defp answer({:manifest_request, %{}}, state),
    do: {:reply, {:ok, {:manifest, state.manifest}}, state}

  # Hibernating drops the modules from this process's memory, which may otherwise keep them for long.
  defp answer({:push, push}, state) do
    case Loader.apply_push(push, state.manifest) do
      {:ok, outcome, manifest} ->
        {:reply, {:ok, {:push_reply, outcome}}, %{state | manifest: manifest}, :hibernate}

      {:refused, problems} ->
        {:reply, {:ok, {:push_refused, problems}}, state, :hibernate}
    end
  end

  # The code is used up either way. A machine isn't trusted if that would be lost at the next start.
  defp save_pairing(state, trust) do
    case Trust.save(trust, state.trust_path) do
      :ok ->
        {:reply, :ok, put_trust(state, trust)}

      {:error, reason} ->
        text = "the target couldn't write down the new key: #{:file.format_error(reason)}"
        {:reply, {:error, text}, put_trust(state, %{state.trust | pairing: nil})}
    end
  end

  defp put_trust(state, trust) do
    Trust.publish(trust, state.connection.trust)
    %{state | trust: trust}
  end

  @impl GenServer
  def handle_info({:EXIT, _pid, {:shutdown, :listener_closed} = reason}, state),
    do: {:stop, reason, state}

  def handle_info({:EXIT, pid, _reason}, state) do
    if pid in state.connections do
      connections =
        state.connections |> MapSet.delete(pid) |> MapSet.put(start_connection(state.connection))

      {:noreply, %{state | connections: connections}}
    else
      {:noreply, state}
    end
  end

  # An exit with reason :normal doesn't end linked processes, and one of them may be serving.
  @impl GenServer
  def terminate(_reason, state) do
    Enum.each(state.connections, &Process.exit(&1, :shutdown))
    :ssl.close(state.connection.listener)
  end

  defp now, do: System.monotonic_time(:millisecond)
end
