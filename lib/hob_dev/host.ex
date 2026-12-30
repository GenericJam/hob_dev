defmodule HobDev.Host do
  @moduledoc """
  Takes modules from a paired development machine and loads them into the VM it runs in.

  It runs code it is sent, so what matters first is who can send it any:

  - It listens on loopback and refuses every other address. How a target decides whom to trust across
    a network isn't settled; `decisions/2026-12-30-pushing-to-other-machines.md` has the choices.
  - Both sides of a connection show a key (TLS 1.3). A key this host doesn't know is refused in the
    handshake, unless a pairing is open. Then it may send one message of at most 128 bytes, asking
    to be paired (`HobDev.Host.Pairing`).
  - At most 16 sockets are open at a time, and a caller has 10 seconds to show that it is trusted
    (`HobDev.Host.Connection`).

  A trusted machine can run any code here, as the user this program runs as. What is checked after
  that is for its own good: the versions, and the whole push before any of it is loaded
  (`HobDev.Host.Loader`).

  Pushes are taken one at a time. What was pushed is in the VM's memory only: it stays when the host stops
  and is gone when the VM does.
  """

  use GenServer

  alias HobDev.Host.{Connection, Loader, Pairing, Trust}
  alias HobDev.Push.{Identity, PairingCode, Version}

  @connections 16
  @time_to_authenticate 10_000
  @send_timeout 30_000

  @type option ::
          {:dir, Path.t()}
          | {:ip, :inet.ip_address()}
          | {:port, :inet.port_number()}
          | {:native, Version.native()}
          | {:time_to_authenticate, pos_integer()}

  @doc """
  Starts the host.

  - `:dir` (required): the directory for its key and the keys it trusts, made if it isn't there. Several
    hosts may use one: they have the same key and trust the same machines. The host doesn't start if the
    key is damaged, if others can read it or write to the directory, or if everyone can write to one it is
    in that has no sticky bit. No group with other people in it may write to those either, which isn't
    checked. On Windows none of these rights are checked.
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
  @spec peers(GenServer.server()) :: {:ok, %{String.t() => String.t()}} | {:error, File.posix()}
  def peers(host), do: GenServer.call(host, :peers)

  @doc """
  Stops taking code from a machine, also on a connection it has open, and by every host that uses the same
  directory. An error means that the machine is still trusted.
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
    trust_dir = Path.join(dir, "trusted")

    with :ok <- check_loopback(options[:ip]),
         :ok <- Trust.prepare(dir),
         :ok <- Trust.prepare(trust_dir),
         {:ok, identity} <- Identity.load_or_create(Path.join(dir, "identity.json")),
         {:ok, listener, port} <- listen(options[:ip], options[:port]) do
      table = :ets.new(__MODULE__, [:protected, read_concurrency: true])
      Connection.publish(table, nil)

      connection = %Connection{
        host: self(),
        listener: listener,
        identity: identity,
        trust_dir: trust_dir,
        pairing: table,
        version: Version.current(options[:native]),
        time_to_authenticate: options[:time_to_authenticate]
      }

      {:ok,
       %{
         address: {options[:ip], port},
         pairing: nil,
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

  defp listen(ip, port) do
    options = [
      # A port, whatever the VM is configured to use: `HobDev.Host.Connection` monitors it.
      {:inet_backend, :inet},
      :binary,
      ip: ip,
      # Callers wait here until there is a place. Erlang's 5 is soon full, and macOS then refuses
      # the next one, also a trusted machine.
      backlog: 128,
      active: false,
      nodelay: true,
      reuseaddr: true,
      send_timeout: @send_timeout,
      send_timeout_close: true
    ]

    # The address is matched, so that what the system did is checked and not only what was asked.
    with {:ok, listener} <- :gen_tcp.listen(port, options),
         {:ok, {^ip, port}} <- :inet.sockname(listener),
         do: {:ok, listener, port}
  end

  defp start_connection(connection) do
    {:ok, pid} = Connection.start_link(connection)
    pid
  end

  @impl GenServer
  def handle_call(:port, _from, %{address: {_ip, port}} = state), do: {:reply, port, state}

  def handle_call(:peers, _from, state),
    do: {:reply, Trust.peers(state.connection.trust_dir), state}

  def handle_call({:forget, fingerprint}, _from, state),
    do: {:reply, Trust.forget(state.connection.trust_dir, fingerprint), state}

  def handle_call(:open_pairing, _from, %{address: {ip, port}} = state) do
    secret = PairingCode.new_secret()
    code = %{address: ip, port: port, fingerprint: fingerprint(state), secret: secret}
    {:reply, PairingCode.encode(code), put_pairing(state, Pairing.open(secret, now()))}
  end

  # The code is used up whether or not the key can be written down.
  def handle_call({:pair, {client, proof, label}}, _from, state) do
    {result, pairing} = Pairing.check(state.pairing, fingerprint(state), client, proof, now())

    reply =
      with :ok <- result,
           {:error, reason} <- Trust.add(state.connection.trust_dir, client, label),
           do:
             {:error, "the target couldn't write down the new key: #{:file.format_error(reason)}"}

    {:reply, reply, put_pairing(state, pairing)}
  end

  # Asked here and not in the connection's process, so that nothing is taken from a machine once
  # `forget/2` has returned.
  def handle_call({:request, client, request}, _from, state) do
    if Trust.trusted?(state.connection.trust_dir, client),
      do: answer(request, state),
      else: {:reply, :not_trusted, state}
  end

  defp answer({:manifest_request, %{}}, state),
    do: {:reply, {:ok, {:manifest, Loader.manifest()}}, state}

  # Hibernating drops the modules from this process's memory, which may otherwise keep them for long.
  defp answer({:push, push}, state) do
    reply =
      case Loader.apply_push(push) do
        {:ok, outcome} -> {:push_reply, outcome}
        :outdated -> {:push_outdated, %{}}
        {:refused, problems} -> {:push_refused, problems}
      end

    {:reply, {:ok, reply}, state, :hibernate}
  end

  defp fingerprint(state), do: state.connection.identity.fingerprint

  defp put_pairing(state, pairing) do
    Connection.publish(state.connection.pairing, pairing)
    %{state | pairing: pairing}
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

  # Whatever else runs in this VM may send something here by mistake. That shouldn't end the host.
  def handle_info(_unexpected, state), do: {:noreply, state}

  # An exit with reason :normal doesn't end linked processes, and one of them may be serving.
  @impl GenServer
  def terminate(_reason, state) do
    Enum.each(state.connections, &Process.exit(&1, :shutdown))
    :gen_tcp.close(state.connection.listener)
  end

  defp now, do: System.monotonic_time(:millisecond)
end
