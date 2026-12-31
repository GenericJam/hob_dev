defmodule HobDev.TestSupport.Wire do
  @moduledoc false

  import ExUnit.Callbacks

  alias HobDev.Push.Identity

  @localhost {127, 0, 0, 1}
  @timeout 30_000

  @doc "A TLS connection to `port` that shows `identity` and accepts whatever answers."
  def connect(port, identity, options \\ []) do
    options = [:binary, active: false, server_name_indication: :disable] ++ options

    options =
      Keyword.merge(Identity.tls_options(identity, fn _any -> true end), Keyword.new(tl(options)))

    :ssl.connect(@localhost, port, [:binary | options], @timeout)
  end

  @doc """
  Something that listens like a target but does what `serve` says with the first connection. It
  accepts any key. Returns its port, and a task with what `serve` returned, or the handshake's error.
  """
  def start_fake(identity, serve, tls_options \\ []) do
    # Its notices would be taken for the host's.
    options = [
      :binary,
      ip: @localhost,
      active: false,
      fail_if_no_peer_cert: true,
      log_level: :error
    ]

    tls_options = Keyword.merge(Identity.tls_options(identity, fn _any -> true end), tls_options)
    options = options ++ tls_options
    {:ok, listener} = :ssl.listen(0, options)
    on_exit(fn -> :ssl.close(listener) end)
    {:ok, {_address, port}} = :ssl.sockname(listener)

    task =
      Task.async(fn ->
        {:ok, socket} = :ssl.transport_accept(listener, @timeout)
        with {:ok, tls} <- :ssl.handshake(socket, @timeout), do: serve.(tls)
      end)

    {port, task}
  end

  @doc """
  Stands between a client and `port`, passing on one connection. Returns its own port and a function
  that makes it meddle with the next bytes from the client: `:flip` changes one bit, and
  `{:cut, size}` passes on that many bytes and hangs up. `:stop_reading` makes it read nothing more from
  `port`, and pass on the client's bytes as before.
  """
  def start_relay(port) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ip: @localhost, active: false])
    {:ok, relay_port} = :inet.port(listener)

    pid =
      start_supervised!(
        {Task,
         fn ->
           {:ok, client} = :gen_tcp.accept(listener, @timeout)

           {:ok, target} =
             :gen_tcp.connect(@localhost, port, [:binary, active: :once, recbuf: 4096])

           :ok = :inet.setopts(client, active: true)
           relay(client, target, nil)
         end},
        id: make_ref()
      )

    :ok = :gen_tcp.controlling_process(listener, pid)

    meddle = fn how ->
      ref = make_ref()
      send(pid, {:meddle, how, self(), ref})

      receive do
        ^ref -> :ok
      after
        @timeout -> raise "the relay is gone"
      end
    end

    {relay_port, meddle}
  end

  defp relay(client, target, meddle) do
    receive do
      {:meddle, :stop_reading, from, ref} ->
        :inet.setopts(target, active: false)
        send(from, ref)
        relay(client, target, meddle)

      {:meddle, how, from, ref} ->
        send(from, ref)
        relay(client, target, how)

      {:tcp, ^target, bytes} ->
        :gen_tcp.send(client, bytes)
        :inet.setopts(target, active: :once)
        relay(client, target, meddle)

      {:tcp, ^client, bytes} when meddle == :flip ->
        size = byte_size(bytes) - 1
        <<start::binary-size(^size), last>> = bytes
        :gen_tcp.send(target, [start, Bitwise.bxor(last, 1)])
        relay(client, target, nil)

      {:tcp, ^client, bytes} when is_tuple(meddle) ->
        {:cut, size} = meddle
        :gen_tcp.send(target, binary_part(bytes, 0, size))
        :gen_tcp.close(target)
        :gen_tcp.close(client)

      {:tcp, ^client, bytes} ->
        :gen_tcp.send(target, bytes)
        relay(client, target, meddle)

      {:tcp_closed, _either} ->
        :gen_tcp.close(target)
        :gen_tcp.close(client)
    end
  end
end
