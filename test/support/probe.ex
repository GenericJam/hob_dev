defmodule HobDev.TestSupport.Probe do
  @moduledoc false
  # What the tests run inside the other BEAM.

  alias HobDev.{Host, Push}
  alias HobDev.Push.Identity

  @doc "How many TCP sockets this VM has open, its listeners included."
  def count_sockets do
    Enum.count(Port.list(), &(Port.info(&1, :name) == {:name, ~c"tcp_inet"}))
  end

  @doc """
  Starts a process that calls `value/0` of two modules in turn, for as long as it lives. Their values are
  their versions, which only go up. So whoever is asked second can't have the lower one, unless the two
  were not changed together.
  """
  def start_watch(one, other), do: spawn(fn -> watch(one, other, 0, []) end)

  def stop_watch(pid) do
    send(pid, {:stop, self()})

    receive do
      {:watched, rounds, mixed} -> {rounds, Enum.uniq(mixed)}
    end
  end

  defp watch(one, other, rounds, mixed) do
    {a, b} = {one.value(), other.value()}
    {c, d} = {other.value(), one.value()}
    mixed = if a > b or c > d, do: [{a, b, c, d} | mixed], else: mixed

    receive do
      {:stop, from} -> send(from, {:watched, rounds, mixed})
    after
      0 -> watch(one, other, rounds + 1, mixed)
    end
  end

  @doc "Pairs with a host in this VM through the network, and pushes. Returns what came of it."
  def pair_and_push(host, modules) do
    identity = Identity.generate()
    words = Host.open_pairing(host)

    with {:ok, target} <- Push.pair(Host.address(host), words, identity, "laptop"),
         {:ok, connection} <- Push.connect(target, identity) do
      result = Push.push(connection, modules)
      Push.close(connection)
      result
    end
  end

  @doc "What a caller from one address of this machine gets from another: a TLS answer, or nothing."
  def call_from(from, {address, port}) do
    options = [:binary, active: false, ip: from]

    with {:ok, socket} <- :gen_tcp.connect(address, port, options, 10_000) do
      :gen_tcp.send(socket, "not TLS")
      :gen_tcp.recv(socket, 0, 10_000)
    end
  end

  @doc "Opens silent connections from each of the addresses, which stay as long as this VM."
  def hold_from(addresses, {address, port}) do
    for from <- addresses do
      spawn(fn ->
        {:ok, _socket} = :gen_tcp.connect(address, port, [active: false, ip: from], 10_000)
        Process.sleep(:infinity)
      end)
    end
  end

  @doc "How many places of a host in this VM are taken."
  def places(host) do
    %{connection: %{table: table}} = :sys.get_state(host)
    # The other row is the pairing.
    :ets.info(table, :size) - 1
  end

  @doc "Writes everything this VM logs to a file, in Erlang's own format."
  def log_to(path) do
    :ok = :logger.remove_handler(:default)
    :ok = :logger.set_primary_config(:level, :all)
    :ok = :logger.add_handler(:file, :logger_std_h, %{config: %{file: String.to_charlist(path)}})
  end
end
