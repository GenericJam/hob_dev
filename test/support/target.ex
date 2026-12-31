defmodule HobDev.TestSupport.Target do
  @moduledoc false

  import ExUnit.Callbacks

  alias HobDev.Host
  alias HobDev.Push
  alias HobDev.Push.Identity
  alias HobDev.TestSupport.Files

  @call_timeout 60_000

  @doc """
  Starts a second BEAM on this machine and returns the process that controls it.

  ExUnit ends it with the test, or with the module when called in `setup_all`, whatever the result.
  If this VM is killed, the other sees its standard input close and halts. The two talk over
  standard input and output, so neither is a distributed node and neither listens for one.
  """
  def start_vm(flags \\ [], more \\ %{}) do
    paths =
      for app <- [:elixir, :logger, :hob_dev], do: :filename.join(:code.lib_dir(app), "ebin")

    options = %{
      connection: :standard_io,
      wait_boot: @call_timeout,
      args: ["+S", "2:2", "-kernel", "logger_level", "none"] ++ flags ++ ["-pa" | paths],
      # A test may bring this VM down on purpose.
      env: [{~c"ERL_CRASH_DUMP_BYTES", ~c"0"}]
    }

    options = Map.merge(%{options | args: Enum.map(options.args, &to_charlist/1)}, more)

    {:ok, vm, _node} =
      start_supervised(%{
        id: make_ref(),
        start: {:peer, :start_link, [options]},
        restart: :temporary
      })

    vm
  end

  @doc """
  Starts a second BEAM in a network of its own, in which this machine has the `addresses`, and which has no
  way out: nothing there can be reached from this one, and nothing on the real network from there.
  """
  def start_vm_in_own_network(addresses) do
    commands = Enum.map_join(addresses, &"ip address add #{&1} dev lo && ")
    script = "ip link set lo up && #{commands}exec erl \"$@\""
    arguments = ["--map-root-user", "--net", "sh", "-c", script, "erl"]
    exec = {:os.find_executable(~c"unshare"), Enum.map(arguments, &to_charlist/1)}
    start_vm([], %{exec: exec})
  end

  @doc """
  Why `start_vm_in_own_network/1` can't be used on this machine, or false.

  With `HOB_DEV_NETWORK_TESTS=required`, as in CI, it raises instead: tests that are always skipped guard
  nothing.
  """
  def no_own_network do
    try = ~w(--map-root-user --net ip link set lo up)

    works? =
      System.find_executable("unshare") != nil and System.find_executable("ip") != nil and
        match?({_output, 0}, System.cmd("unshare", try, stderr_to_stdout: true))

    why = "no network of its own here (unshare --map-root-user --net)"

    cond do
      works? -> false
      System.get_env("HOB_DEV_NETWORK_TESTS") == "required" -> raise why
      true -> why
    end
  end

  @doc "Calls a function in the other BEAM."
  def call(vm, module, function, arguments),
    do: :peer.call(vm, module, function, arguments, @call_timeout)

  @doc "Starts a host in the other BEAM. Ended with the test."
  def start_host(vm, options \\ []) do
    options = Keyword.put_new_lazy(options, :dir, &Files.temp_dir/0)
    # The process that `call/4` runs in is gone when it returns, and a link would end the host.
    {:ok, host} = call(vm, GenServer, :start, [Host, options])
    # A VM the test started itself is gone by now, and the host with it.
    on_exit(fn -> if Process.alive?(vm), do: stop_host(vm, host) end)
    host
  end

  def stop_host(vm, host) do
    if call(vm, Process, :alive?, [host]), do: call(vm, GenServer, :stop, [host])
  end

  @doc "Pairs a new identity with a host in the other BEAM."
  def pair(vm, host) do
    identity = Identity.generate()
    words = call(vm, Host, :open_pairing, [host])
    {:ok, target, _system} = Push.pair(call(vm, Host, :address, [host]), words, identity, "test")
    {target, identity}
  end

  def connect({target, identity}) do
    {:ok, connection} = Push.connect(target, identity)
    connection
  end

  @doc "What a function of a pushed module returns in the other BEAM."
  def value(vm, name, function \\ :value),
    do: call(vm, String.to_existing_atom(name), function, [])

  @doc "Whether the other BEAM has the module, by a name that may not be an atom there."
  def loaded?(vm, name), do: call(vm, :erlang, :module_loaded, [String.to_atom(name)])
end
