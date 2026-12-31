defmodule HobDev.NetworkTest do
  # The host listens on something other than loopback here. So it runs in a network of its own, which the
  # kernel makes for one process and which nothing outside can reach.
  use ExUnit.Case, async: true

  alias HobDev.Host
  alias HobDev.Push.Address
  alias HobDev.TestSupport.{BeamFixture, Files, Probe, Target}

  @moduletag :capture_log
  @moduletag skip: Target.no_own_network()

  @lan {192, 168, 77, 1}
  @ula {0xFD00, 0x77, 0, 0, 0, 0, 0, 1}
  @public {203, 0, 113, 5}

  setup do
    %{vm: Target.start_vm_in_own_network(["192.168.77.1/24", "203.0.113.5/32"])}
  end

  defp add(vm, address, more \\ []) do
    arguments = ["address", "add", address, "dev", "lo"] ++ more
    assert {"", 0} = Target.call(vm, System, :cmd, ["ip", arguments])
  end

  defp start_error(vm, ip) do
    options = [dir: Files.temp_dir(), ip: ip]
    {:error, reason} = Target.call(vm, GenServer, :start, [Host, options])
    reason
  end

  defp push(vm, host) do
    name = BeamFixture.unique_name("Network")
    # Those of a host before are in the VM still, and are deleted by this.
    modules = BeamFixture.modules([BeamFixture.value(name, 1)])
    assert {:ok, %{loaded: [^name]}} = Target.call(vm, Probe, :pair_and_push, [host, modules])
    assert Target.value(vm, name) == 1
  end

  test "the network it runs in is its own", %{vm: vm} do
    refute @lan in Address.own()
    own = Target.call(vm, Address, :own, [])
    assert Enum.sort(own) == Enum.sort([{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}, @lan, @public])
  end

  test "a target listens on its private address when asked to, and nowhere else", %{vm: vm} do
    for ip <- [@lan, :network] do
      host = Target.start_host(vm, ip: ip)
      assert {@lan, port} = Target.call(vm, Host, :address, [host])
      push(vm, host)

      for other <- [{127, 0, 0, 1}, @public] do
        assert Target.call(vm, Probe, :call_from, [other, {other, port}]) ==
                 {:error, :econnrefused}
      end
    end
  end

  test "a public address is refused, though the machine has it", %{vm: vm} do
    assert start_error(vm, @public) == {:not_private, @public}
    assert start_error(vm, {0, 0, 0, 0}) == {:not_private, {0, 0, 0, 0}}
    assert start_error(vm, {192, 168, 77, 3}) == {:not_this_machine, {192, 168, 77, 3}}
  end

  test "of several private addresses one has to be chosen", %{vm: vm} do
    add(vm, "100.101.102.103/32")
    add(vm, "fd00:77::1/64", ["nodad"])
    several = [@lan, {100, 101, 102, 103}, @ula]
    assert {:choose_address, named} = start_error(vm, :network)
    assert Enum.sort(named) == Enum.sort(several)

    for ip <- several, do: push(vm, Target.start_host(vm, ip: ip))
  end

  test "a caller from the internet is hung up on before TLS", %{vm: vm} do
    host = Target.start_host(vm, ip: @lan)
    address = Target.call(vm, Host, :address, [host])

    # An alert, so TLS was reached.
    assert {:ok, <<21, _alert::binary>>} = Target.call(vm, Probe, :call_from, [@lan, address])

    for from <- [@public, {127, 0, 0, 1}] do
      assert {:error, reason} = Target.call(vm, Probe, :call_from, [from, address])
      assert reason in [:closed, :econnreset, :einval]
    end
  end
end
