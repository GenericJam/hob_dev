defmodule HobDev.TestSupport.BeamFixture do
  @moduledoc false

  def compile_to_dir!(dir, sources) when is_list(sources) do
    File.mkdir_p!(dir)

    for {filename, source} <- sources do
      path = Path.join(dir, filename)
      File.mkdir_p!(Path.dirname(path))
      compiled = Code.compile_string(source, path)

      for {mod, bin} <- compiled do
        beam_path = Path.join(dir, "#{mod}.beam")
        File.write!(beam_path, bin)
        :code.purge(mod)
        :code.delete(mod)
      end
    end

    dir
  end

  def counter_source(tag, doc \\ "Counter fixture") do
    """
    defmodule HobDev.PushFixture.Counter do
      @moduledoc "#{doc}"
      use GenServer

      def start_link(initial), do: GenServer.start_link(__MODULE__, initial)
      def inc(pid, delta \\\\ 1), do: GenServer.call(pid, {:inc, delta})
      def read(pid), do: GenServer.call(pid, :read)

      @impl GenServer
      def init(initial), do: {:ok, initial}

      @impl GenServer
      def handle_call({:inc, delta}, _from, count), do: {:reply, count + delta, count + delta}
      def handle_call(:read, _from, count), do: {:reply, {:#{tag}, count}, count}
    end
    """
  end

  def helper_source(value) do
    """
    defmodule HobDev.PushFixture.Helper do
      def value, do: #{inspect(value)}
    end
    """
  end

  def nif_source(version_tag) do
    """
    defmodule HobDev.PushFixture.FakeNif do
      def version, do: :#{version_tag}
      def load_stub, do: :erlang.load_nif(~c"hob_dev_missing_nif_for_test", 0)
    end
    """
  end

  def peer_start_host(peer, opts) do
    # `:peer.call` runs inside a transient process on older patterns, so start
    # under an explicit unlinked host process via `GenServer.start/3`.
    {:ok, host} = :peer.call(peer, GenServer, :start, [HobDev.Host, opts, []])
    host
  end

  def start_peer! do
    code_paths = Enum.flat_map(:code.get_path(), fn p -> [~c"-pa", p] end)
    {:ok, peer, _node} = :peer.start_link(%{connection: :standard_io, args: code_paths ++ [~c"+S", ~c"2"]})
    peer
  end

  def temp_dir!(prefix) do
    dir = Path.join(System.tmp_dir!(), "#{prefix}-#{System.unique_integer([:positive])}")
    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    dir
  end
end
