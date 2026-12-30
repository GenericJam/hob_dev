defmodule HobDev.TestSupport.Probe do
  @moduledoc false
  # What the tests run inside the other BEAM.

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

  @doc "Writes everything this VM logs to a file, in Erlang's own format."
  def log_to(path) do
    :ok = :logger.remove_handler(:default)
    :ok = :logger.set_primary_config(:level, :all)
    :ok = :logger.add_handler(:file, :logger_std_h, %{config: %{file: String.to_charlist(path)}})
  end
end
