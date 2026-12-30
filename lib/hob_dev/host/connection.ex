defmodule HobDev.Host.Connection do
  @moduledoc """
  One of the host's processes that wait for a connection, serve it and end.

  Until the caller has shown a trusted key and said what versions it runs, it is on a clock: the
  process ends when the time is up, whatever it is doing, and the socket with it. That covers a caller
  that is silent, one that sends a byte at a time, and one that never reads.
  """

  alias HobDev.Host.Trust
  alias HobDev.Push.{Identity, Protocol, Version}

  @accept_pause 200
  @idle_timeout :timer.minutes(10)

  # `:ssl` keeps the private key in the listener, and a crash prints the state it happened in.
  @derive {Inspect, except: [:listener]}
  @enforce_keys [:host, :listener, :trust, :version, :time_to_authenticate]
  defstruct @enforce_keys

  @typedoc "`trust` is the table `HobDev.Host.Trust.publish/2` writes."
  @type t :: %__MODULE__{
          host: pid(),
          listener: :ssl.sslsocket(),
          trust: :ets.table(),
          version: Version.t(),
          time_to_authenticate: pos_integer()
        }

  @doc "Starts a process that serves the next connection, linked to the caller."
  @spec start_link(t()) :: {:ok, pid()}
  def start_link(%__MODULE__{} = context), do: Task.start_link(fn -> accept(context) end)

  defp accept(context) do
    case :ssl.transport_accept(context.listener) do
      {:ok, socket} ->
        {:ok, clock} = :timer.exit_after(context.time_to_authenticate, :shutdown)
        authenticate(socket, clock, context)

      # The host must not start another process for this: that one would end at once too.
      {:error, :closed} ->
        exit({:shutdown, :listener_closed})

      # Out of file descriptors, say. The host starts another process at once, so without a pause
      # the two would spin.
      {:error, _reason} ->
        Process.sleep(@accept_pause)
    end
  end

  # The TLS handshake has already refused a key the host has no use for. The question is asked again
  # because the answer decides what this caller may do, and may have changed since.
  defp authenticate(socket, clock, context) do
    with {:ok, tls} <- :ssl.handshake(socket),
         {:ok, certificate} <- :ssl.peercert(tls) do
      fingerprint = Identity.fingerprint(certificate)

      case Trust.role(context.trust, fingerprint, System.monotonic_time(:millisecond)) do
        :trusted -> greet(tls, [:hello, :pair_request], fingerprint, clock, context)
        :pairing -> greet(tls, [:pair_request], fingerprint, clock, context)
        :unknown -> :ok
      end

      :ssl.close(tls)
    end
  end

  defp greet(tls, allowed, fingerprint, clock, context) do
    case Protocol.recv_message(tls, allowed, :infinity) do
      {:ok, {:hello, version}} ->
        check_version(tls, version, fingerprint, clock, context)

      {:ok, {:pair_request, %{proof: proof, label: label}}} ->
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
        with :ok <- Protocol.send_message(tls, {:hello_reply, %{accepted?: true, texts: notes}}) do
          :timer.cancel(clock)
          serve(tls, fingerprint, context.host)
        end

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
