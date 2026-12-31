defmodule HobDev.Host.Connection do
  @moduledoc """
  One of the host's processes that wait for a connection, serve it and end.

  The process outlives the socket. The host starts another one when this one ends, so that is what keeps
  the number of open sockets to the number of processes. `:ssl` alone doesn't: after a failed handshake
  it returns at once, and holds on to the socket until the caller hangs up or five seconds have passed.

  Until the caller has shown a trusted key and said what versions it runs, the socket is on a clock.
  When the time is up it is closed, whatever is being waited for. That covers a caller that is silent,
  one that sends a byte at a time, and one that never reads.

  A caller from an address this host has nothing to do with is hung up on before a byte is read, and so is
  one whose address has four places already (`HobDev.Push.Address.machine/1`). So one machine can't take them
  all. One that claims several addresses can.
  """

  alias HobDev.Host.{Pairing, Trust}
  alias HobDev.Push.{Address, Identity, Protocol, Srp, Version}

  @accept_pause 200
  @idle_timeout :timer.minutes(10)

  # Time for the caller to read why it was refused and hang up. Until then its socket stays open.
  @last_words 1_000

  # For each message of a handshake. Those with certificates of the kind used here are far smaller.
  @max_handshake 16 * 1024

  @per_address 4

  @enforce_keys [
    :host,
    :listener,
    :address,
    :identity,
    :trust_dir,
    :table,
    :version,
    :apps,
    :time_to_authenticate
  ]
  defstruct @enforce_keys

  @typedoc """
  `table` has the open pairing, for the handshakes, because the host may be busy loading, and a row for
  each caller: the process that serves it and its address. `apps` are those a push may replace.
  """
  @type t :: %__MODULE__{
          host: pid(),
          listener: :gen_tcp.socket(),
          address: :inet.ip_address(),
          identity: Identity.t(),
          trust_dir: Path.t(),
          table: :ets.table(),
          version: Version.t(),
          apps: [String.t()],
          time_to_authenticate: pos_integer()
        }

  @doc "Starts a process that serves the next connection, linked to the caller."
  @spec start_link(t()) :: {:ok, pid()}
  def start_link(%__MODULE__{} = context), do: Task.start_link(fn -> accept(context) end)

  @doc "A table for `t:t/0`, without a pairing."
  @spec new_table() :: :ets.table()
  def new_table do
    table = :ets.new(__MODULE__, [:public, read_concurrency: true])
    publish(table, nil)
    table
  end

  @doc "Notes which pairing is open."
  @spec publish(:ets.table(), Pairing.t() | nil) :: true
  def publish(table, pairing), do: :ets.insert(table, {:pairing, pairing})

  @doc "Gives back the place of a process that has ended."
  @spec give_back(:ets.table(), pid()) :: true
  def give_back(table, pid), do: :ets.delete(table, pid)

  defp accept(context) do
    case :gen_tcp.accept(context.listener) do
      {:ok, socket} ->
        if place?(socket, context) do
          serve(socket, context)
          give_back(context.table, self())
        else
          # The same process waits for the next one, so that a flood of these isn't work for the host.
          cut_off(socket)
          accept(context)
        end

      # The host must not start another process for this: that one would end at once too.
      {:error, :closed} ->
        exit({:shutdown, :listener_closed})

      # Out of file descriptors, say. The host starts another process at once, so without a pause
      # the two would spin.
      {:error, _reason} ->
        Process.sleep(@accept_pause)
    end
  end

  # The row is written before the rows are counted, so two callers that come at once can't both be the
  # fourth. Both may be refused.
  defp place?(socket, %{table: table} = context) do
    with {:ok, {address, _port}} <- :inet.peername(socket),
         true <- Address.caller?(address, context.address) do
      machine = Address.machine(address)
      :ets.insert(table, {self(), machine})
      place? = :ets.select_count(table, [{{:_, machine}, [], [true]}]) <= @per_address
      if not place?, do: give_back(table, self())
      place?
    else
      _gone_or_foreign -> false
    end
  end

  defp serve(socket, context) do
    closed = Port.monitor(socket)
    clock = start_clock(socket, context.time_to_authenticate)
    authenticate(socket, clock, context)
    stop_clock(clock)
    await_closed(socket, closed)
  end

  defp start_clock(socket, time) do
    {:ok, timer} = :timer.apply_after(time, fn -> cut_off(socket) end)
    {timer, socket}
  end

  defp stop_clock({timer, _socket}), do: :timer.cancel(timer)

  # Nothing more is expected of the caller. `:ssl` would wait five seconds for it to hang up, and thirty for
  # it to read.
  defp begin_last_words({_timer, socket} = clock, time \\ @last_words) do
    stop_clock(clock)
    start_clock(socket, time)
  end

  defp await_closed(socket, closed) do
    receive do
      {:DOWN, ^closed, :port, _socket, _reason} -> :ok
    after
      @last_words -> cut_off(socket)
    end
  end

  # Without lingering, closing waits until the caller has read what was sent to it, which it may never do.
  defp cut_off(socket) do
    :inet.setopts(socket, linger: {true, 0})
    :gen_tcp.close(socket)
  end

  defp authenticate(socket, clock, context) do
    with {:ok, tls} <- :ssl.handshake(socket, tls_options(context), :infinity),
         {:ok, certificate} <- :ssl.peercert(tls) do
      fingerprint = Identity.fingerprint(certificate)

      # A key that isn't trusted got through the handshake because a pairing was open. Whether it still
      # is, the host says when asked to pair.
      allowed =
        if Trust.trusted?(context.trust_dir, fingerprint),
          do: [:hello, :pair_start],
          else: [:pair_start]

      greet(tls, allowed, fingerprint, clock, context)

      # One that is trusted may have an answer on its way that has to be sent again.
      if Trust.trusted?(context.trust_dir, fingerprint),
        do: begin_last_words(clock, context.time_to_authenticate),
        else: begin_last_words(clock)

      :ssl.close(tls)
    end
  end

  defp tls_options(context) do
    Identity.tls_options(context.identity, &expected?(&1, context)) ++
      [
        fail_if_no_peer_cert: true,
        max_handshake_size: @max_handshake,
        # `:ssl` writes a notice about every handshake that fails, so any stranger could fill the log.
        log_level: :error
      ]
  end

  defp expected?(fingerprint, context),
    do: Trust.trusted?(context.trust_dir, fingerprint) or open_pairing(context) != nil

  defp open_pairing(context) do
    [{:pairing, pairing}] = :ets.lookup(context.table, :pairing)
    if Pairing.open?(pairing, System.monotonic_time(:millisecond)), do: pairing
  end

  defp greet(tls, allowed, fingerprint, clock, context) do
    case Protocol.recv_message(tls, allowed, :infinity) do
      {:ok, {:hello, version}} ->
        check_version(tls, version, fingerprint, clock, context)

      {:ok, {:pair_start, %{a: a}}} ->
        pairing = open_pairing(context)

        cond do
          pairing == nil -> refuse(tls, :no_pairing)
          # Before the arithmetic, which takes milliseconds.
          not Srp.public?(a) -> explain(tls, {:malformed, :pair_start})
          true -> pair(tls, a, pairing, fingerprint, clock, context)
        end

      {:error, reason} ->
        explain(tls, reason)
    end
  end

  defp pair(tls, a, pairing, fingerprint, clock, context) do
    verifier = pairing.verifier.()
    {b, _private} = keys = Srp.host_keys(verifier)

    with {:ok, key} <- Srp.host_key(verifier, keys, a),
         :ok <- Protocol.send_message(tls, {:pair_challenge, %{salt: pairing.salt, b: b}}),
         {:ok, {:pair_proof, %{proof: proof, label: label}}} <-
           Protocol.recv_message(tls, [:pair_proof], :infinity) do
      # The host may be busy for longer than the clock allows. Cut off now, the caller would be told
      # nothing and could be trusted all the same.
      stop_clock(clock)
      exchange = %{host: context.identity.fingerprint, client: fingerprint, a: a, b: b}
      expected = Srp.client_proof(key, exchange, label)

      request = %{
        id: pairing.id,
        expected: expected,
        proof: proof,
        client: fingerprint,
        label: label
      }

      result = GenServer.call(context.host, {:pair, request}, :infinity)

      case result do
        :ok ->
          begin_last_words(clock, context.time_to_authenticate)
          proof = Srp.host_proof(key, exchange, proof)
          Protocol.send_message(tls, {:pair_reply, %{proof: proof, system: system()}})

        {:error, refusal} ->
          begin_last_words(clock)
          refuse(tls, refusal)
      end
    else
      :error -> explain(tls, {:malformed, :pair_start})
      {:error, reason} -> explain(tls, reason)
    end
  end

  defp refuse(tls, refusal), do: Protocol.send_message(tls, {:pair_reply, %{refusal: refusal}})

  defp check_version(tls, version, fingerprint, clock, context) do
    reply = %{apps: context.apps, missing: []}

    case Version.check(context.version, version) do
      {:ok, notes, missing} ->
        stop_clock(clock)

        reply = Map.merge(reply, %{accepted?: true, texts: notes, missing: missing})

        with :ok <- Protocol.send_message(tls, {:hello_reply, reply}),
             do: answer(tls, fingerprint, context.host)

      {:error, problems} ->
        reply = Map.merge(reply, %{accepted?: false, texts: problems})
        Protocol.send_message(tls, {:hello_reply, reply})
    end
  end

  defp system do
    case :os.type() do
      {:win32, _name} -> :windows
      {:unix, :darwin} -> :macos
      {:unix, :linux} -> :linux
      _other -> :other
    end
  end

  defp answer(tls, fingerprint, host) do
    with {:ok, request} <- Protocol.recv_message(tls, [:manifest_request, :push], @idle_timeout),
         {:ok, reply} <- GenServer.call(host, {:request, fingerprint, request}, :infinity),
         :ok <- Protocol.send_message(tls, reply) do
      # The next request may be minutes away, and the last one may have been 64 MiB.
      :erlang.garbage_collect()
      answer(tls, fingerprint, host)
    else
      {:error, reason} -> explain(tls, reason)
      :not_trusted -> :ok
    end
  end

  # Nobody is left to tell, or nothing went wrong.
  defp explain(_tls, reason) when reason in [:closed, :timeout], do: :ok

  defp explain(tls, reason),
    do: Protocol.send_message(tls, {:failure, "the target didn't understand: #{inspect(reason)}"})
end
