defmodule HobDev.Host.Connection do
  @moduledoc """
  One of the host's processes that wait for a connection, serve it and end.

  The process outlives the socket. The host starts another one when this one ends, so that is what keeps
  the number of open sockets to the number of processes. `:ssl` alone doesn't: after a failed handshake
  it returns at once, and holds on to the socket until the caller hangs up or five seconds have passed.

  Until the caller has shown a trusted key and said what versions it runs, the socket is on a clock.
  When the time is up it is closed, whatever is being waited for. That covers a caller that is silent,
  one that sends a byte at a time, and one that never reads.
  """

  alias HobDev.Host.{Pairing, Trust}
  alias HobDev.Push.{Identity, Protocol, Version}

  @accept_pause 200
  @idle_timeout :timer.minutes(10)

  # Time for the caller to read why it was refused and hang up. Until then its socket stays open.
  @last_words 1_000

  # For each message of a handshake. Those with certificates of the kind used here are far smaller.
  @max_handshake 16 * 1024

  @enforce_keys [
    :host,
    :listener,
    :identity,
    :trust_dir,
    :pairing,
    :version,
    :time_to_authenticate
  ]
  defstruct @enforce_keys

  @typedoc "`pairing` is the table in which the host keeps when the open pairing closes."
  @type t :: %__MODULE__{
          host: pid(),
          listener: :gen_tcp.socket(),
          identity: Identity.t(),
          trust_dir: Path.t(),
          pairing: :ets.table(),
          version: Version.t(),
          time_to_authenticate: pos_integer()
        }

  @doc "Starts a process that serves the next connection, linked to the caller."
  @spec start_link(t()) :: {:ok, pid()}
  def start_link(%__MODULE__{} = context), do: Task.start_link(fn -> accept(context) end)

  @doc "Notes in the table when `pairing` closes, for the handshakes: the host may be busy loading."
  @spec publish(:ets.table(), Pairing.t() | nil) :: true
  def publish(table, pairing), do: :ets.insert(table, {:closes_at, pairing && pairing.closes_at})

  defp accept(context) do
    case :gen_tcp.accept(context.listener) do
      {:ok, socket} ->
        closed = Port.monitor(socket)
        {:ok, clock} = :timer.apply_after(context.time_to_authenticate, fn -> cut_off(socket) end)
        authenticate(socket, clock, context)
        :timer.cancel(clock)
        await_closed(socket, closed)

      # The host must not start another process for this: that one would end at once too.
      {:error, :closed} ->
        exit({:shutdown, :listener_closed})

      # Out of file descriptors, say. The host starts another process at once, so without a pause
      # the two would spin.
      {:error, _reason} ->
        Process.sleep(@accept_pause)
    end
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
          do: [:hello, :pair_request],
          else: [:pair_request]

      greet(tls, allowed, fingerprint, clock, context)
      :ssl.close(tls)
    end
  end

  defp tls_options(context) do
    Identity.tls_options(context.identity, &expected?(&1, context)) ++
      [fail_if_no_peer_cert: true, max_handshake_size: @max_handshake]
  end

  defp expected?(fingerprint, context) do
    [{:closes_at, closes_at}] = :ets.lookup(context.pairing, :closes_at)

    Trust.trusted?(context.trust_dir, fingerprint) or
      (closes_at != nil and System.monotonic_time(:millisecond) < closes_at)
  end

  defp greet(tls, allowed, fingerprint, clock, context) do
    case Protocol.recv_message(tls, allowed, :infinity) do
      {:ok, {:hello, version}} ->
        check_version(tls, version, fingerprint, clock, context)

      # The host may be busy for longer than the clock allows. Cut off now, the caller would be told
      # nothing and could be trusted all the same.
      {:ok, {:pair_request, %{proof: proof, label: label}}} ->
        :timer.cancel(clock)
        Protocol.send_message(tls, {:pair_reply, pair(context.host, {fingerprint, proof, label})})

      {:error, reason} ->
        explain(tls, reason)
    end
  end

  defp pair(host, request) do
    case GenServer.call(host, {:pair, request}, :infinity) do
      :ok -> %{paired?: true, text: "paired"}
      {:error, text} -> %{paired?: false, text: text}
    end
  end

  defp check_version(tls, version, fingerprint, clock, context) do
    case Version.check(context.version, version) do
      {:ok, notes} ->
        :timer.cancel(clock)

        with :ok <- Protocol.send_message(tls, {:hello_reply, %{accepted?: true, texts: notes}}),
             do: serve(tls, fingerprint, context.host)

      {:error, problems} ->
        Protocol.send_message(tls, {:hello_reply, %{accepted?: false, texts: problems}})
    end
  end

  defp serve(tls, fingerprint, host) do
    with {:ok, request} <- Protocol.recv_message(tls, [:manifest_request, :push], @idle_timeout),
         {:ok, reply} <- GenServer.call(host, {:request, fingerprint, request}, :infinity),
         :ok <- Protocol.send_message(tls, reply) do
      # The next request may be minutes away, and the last one may have been 64 MiB.
      :erlang.garbage_collect()
      serve(tls, fingerprint, host)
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
