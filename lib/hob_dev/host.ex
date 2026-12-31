defmodule HobDev.Host do
  @moduledoc """
  Takes modules from a paired development machine and loads them into the VM it runs in.

  It runs code it is sent, so what matters first is who can send it any:

  - It listens on loopback, unless it is told at this start to listen on a private address of this machine.
    It refuses every other address, and callers from any (`HobDev.Push.Address`).
  - Both sides of a connection show a key (TLS 1.3). A key this host doesn't know is refused in the
    handshake, unless a pairing is open. Then it may send two messages of at most 256 bytes, to show that
    whoever is at that machine was given the three words shown here (`HobDev.Host.Pairing`).
  - At most 16 sockets are open at a time, four of them to one address, and a caller has 10 seconds to show
    that it is trusted (`HobDev.Host.Connection`).

  A trusted machine can run any code here, as the user this program runs as. What is checked after
  that is for its own good: the versions, and the whole push before any of it is loaded
  (`HobDev.Host.Loader`).

  Pushes are taken one at a time. What was pushed is in the VM's memory only: it stays when the host stops
  and is gone when the VM does.
  """

  use GenServer

  require Logger

  alias HobDev.Host.{Connection, Loader, Pairing, Trust}
  alias HobDev.Push.{Address, Build, Identity, PairingWords}

  @connections 16
  @time_to_authenticate 10_000
  @send_timeout 30_000

  @type option ::
          {:dir, Path.t()}
          | {:ip, :inet.ip_address() | :network}
          | {:port, :inet.port_number()}
          | {:build, Build.t()}
          | {:notify, pid()}
          | {:time_to_authenticate, pos_integer()}

  @typedoc """
  What `:notify` is told, as `{HobDev.Host, event}`. The names are those that machines gave themselves.
  """
  @type event ::
          {:paired, label :: String.t()}
          | {:pairing_over, :last_try | :time_over | :not_saved}
          | {:pushed, label :: String.t(), Loader.outcome()}

  @doc "Where a host that is started by a person keeps its key and the keys it trusts."
  @spec default_dir() :: Path.t()
  def default_dir, do: Path.join(:filename.basedir(:user_data, "hob_dev"), "host")

  @doc "Where the trusted keys are in a host's directory, for `HobDev.Host.Trust`."
  @spec trust_dir(Path.t()) :: Path.t()
  def trust_dir(dir), do: Path.join(dir, "trusted")

  @doc """
  Starts the host.

  - `:dir` (required): the directory for its key and the keys it trusts, made if it isn't there. Several
    hosts may use one: they have the same key and trust the same machines. The host doesn't start if the
    key is damaged, if others can read it or write to the directory, or if everyone can write to one it is
    in that has no sticky bit. No group with other people in it may write to those either, which isn't
    checked. On Windows none of these rights are checked.
  - `:ip`: the address to listen on, `{127, 0, 0, 1}` if not given. For other machines, one of this
    machine's private addresses, or `:network` if it has only one. It has to be asked for at each start, and
    nothing remembers it. An address in 100.64.0.0/10, as Tailscale gives, has to be named: internet providers
    use these too, and there the others are strangers.
  - `:port`: the port; any free one if not given.
  - `:build`: the app that runs in this VM. Its modules are loaded, and pushes may replace them. Without it a
    push can only bring modules this VM doesn't have.
  - `:notify`: a process that is told of `t:event/0`.
  - `:time_to_authenticate`: how long a caller has to show that it is trusted, in milliseconds.
  """
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(options), do: GenServer.start_link(__MODULE__, options)

  @doc "Where the host listens."
  @spec address(GenServer.server()) :: {:inet.ip_address(), :inet.port_number()}
  def address(host), do: GenServer.call(host, :address)

  @doc """
  Lets one machine pair for the next five minutes, and returns the three words it needs.

  Whoever has the words and can reach this machine can run code on it, so they are for the person at the
  screen. A pairing that was open is over.

  Call this only when that person asks for it, never by itself after a pairing failed or ran out: each
  pairing gives strangers five more tries.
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
        :notify,
        build: %Build{},
        ip: {127, 0, 0, 1},
        port: 0,
        time_to_authenticate: @time_to_authenticate
      ])

    # hob_dev is a dependency with `runtime: false`, so its applications may not be running.
    {:ok, _started} = Application.ensure_all_started(:ssl)
    Process.flag(:trap_exit, true)
    dir = Keyword.fetch!(options, :dir)
    trust_dir = trust_dir(dir)

    with {:ok, ip} <- Address.to_listen_on(options[:ip], Address.own()),
         :ok <- Trust.prepare(dir),
         :ok <- Trust.prepare(trust_dir),
         {:ok, identity} <- Identity.load_or_create(Path.join(dir, "identity.json")),
         {:ok, built} <- Loader.adopt(Map.values(options[:build].dirs)),
         {:ok, listener, port} <- listen(ip, options[:port]) do
      connection = %Connection{
        host: self(),
        listener: listener,
        address: ip,
        identity: identity,
        trust_dir: trust_dir,
        table: Connection.new_table(),
        version: Build.version(options[:build]),
        apps: Map.keys(options[:build].dirs),
        time_to_authenticate: options[:time_to_authenticate]
      }

      {:ok,
       %{
         address: {ip, port},
         built: built,
         notify: options[:notify],
         pairing: nil,
         connection: connection,
         connections: MapSet.new(1..@connections, fn _nth -> start_connection(connection) end)
       }}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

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
      # For Unix, where a port stays taken for a while after a host has stopped.
      reuseaddr: true,
      # For Windows, where another program could otherwise take the port as well.
      exclusiveaddruse: true,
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
  def handle_call(:address, _from, state), do: {:reply, state.address, state}

  def handle_call(:peers, _from, state),
    do: {:reply, Trust.peers(state.connection.trust_dir), state}

  def handle_call({:forget, fingerprint}, _from, state),
    do: {:reply, Trust.forget(state.connection.trust_dir, fingerprint), state}

  def handle_call(:open_pairing, _from, state) do
    words = PairingWords.generate()
    now = now()
    pairing = Pairing.open(words, now)
    Process.send_after(self(), {:pairing_closes, pairing.id}, Pairing.time_left(pairing, now))
    {:reply, words, put_pairing(state, pairing)}
  end

  # The words are used up whether or not the key can be written down.
  def handle_call({:pair, request}, _from, state) do
    %{id: id, expected: expected, proof: proof, client: client, label: label} = request
    {result, pairing} = Pairing.check(state.pairing, id, expected, proof, now())

    reply =
      with :ok <- result,
           {:error, reason} <- Trust.add(state.connection.trust_dir, client, label) do
        # Only someone who has the words gets here, so strangers can't fill the log with it.
        Logger.error("can't write down the new key: #{:file.format_error(reason)}")
        {:error, :not_saved}
      end

    case reply do
      :ok ->
        notify(state, {:paired, label})

      {:error, reason} when reason in [:last_try, :time_over, :not_saved] ->
        notify(state, {:pairing_over, reason})

      {:error, _still_open} ->
        :ok
    end

    {:reply, reply, put_pairing(state, pairing)}
  end

  # Asked here and not in the connection's process, so that nothing is taken from a machine once
  # `forget/2` has returned.
  def handle_call({:request, client, request}, _from, state) do
    case Trust.label(state.connection.trust_dir, client) do
      nil -> {:reply, :not_trusted, state}
      label -> answer(request, label, state)
    end
  end

  defp answer({:manifest_request, %{}}, _label, state) do
    manifest = %{modules: Loader.manifest(state.built), built: Map.keys(state.built)}
    {:reply, {:ok, {:manifest, manifest}}, state}
  end

  # Hibernating drops the modules from this process's memory, which may otherwise keep them for long.
  defp answer({:push, push}, label, state) do
    reply =
      case Loader.apply_push(push, state.built) do
        {:ok, outcome} ->
          notify(state, {:pushed, label, outcome})
          {:push_reply, outcome}

        :outdated ->
          {:push_outdated, %{}}

        {:refused, problems} ->
          {:push_refused, problems}
      end

    {:reply, {:ok, reply}, state, :hibernate}
  end

  defp notify(%{notify: nil}, _event), do: :ok
  defp notify(%{notify: pid}, event), do: send(pid, {__MODULE__, event})

  defp put_pairing(state, pairing) do
    Connection.publish(state.connection.table, pairing)
    %{state | pairing: pairing}
  end

  @impl GenServer
  def handle_info({:EXIT, _pid, {:shutdown, :listener_closed} = reason}, state),
    do: {:stop, reason, state}

  def handle_info({:EXIT, pid, _reason}, state) do
    if pid in state.connections do
      # It did so itself, unless it crashed.
      Connection.give_back(state.connection.table, pid)

      connections =
        state.connections |> MapSet.delete(pid) |> MapSet.put(start_connection(state.connection))

      {:noreply, %{state | connections: connections}}
    else
      {:noreply, state}
    end
  end

  # The timer of a pairing that is over, or that another has replaced, matches nothing here.
  def handle_info({:pairing_closes, id}, %{pairing: %{id: id}} = state) do
    notify(state, {:pairing_over, :time_over})
    {:noreply, put_pairing(state, nil)}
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
