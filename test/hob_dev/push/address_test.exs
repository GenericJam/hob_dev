defmodule HobDev.Push.AddressTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Push.Address

  # The ranges once more, as numbers, so that a slip in the patterns shows.
  @private [
    {{10, 0, 0, 0}, 8},
    {{172, 16, 0, 0}, 12},
    {{192, 168, 0, 0}, 16},
    {{169, 254, 0, 0}, 16},
    {{0xFC00, 0, 0, 0, 0, 0, 0, 0}, 7}
  ]
  @shared [{{100, 64, 0, 0}, 10}]
  @loopback [{{127, 0, 0, 0}, 8}, {{0, 0, 0, 0, 0, 0, 0, 1}, 128}]

  defp bits({a, b, c, d}), do: <<a, b, c, d>>
  defp bits(address), do: for(part <- Tuple.to_list(address), into: <<>>, do: <<part::16>>)

  defp in?(address, ranges) do
    bits = bits(address)

    Enum.any?(ranges, fn {start, length} ->
      start = bits(start)

      bit_size(start) == bit_size(bits) and
        binary_part_bits(start, length) == binary_part_bits(bits, length)
    end)
  end

  defp binary_part_bits(bits, length) do
    <<first::bitstring-size(^length), _rest::bitstring>> = bits
    first
  end

  # Half of them near the ranges, where mistakes are.
  defp address do
    any4 = tuple({byte(), byte(), byte(), byte()})
    any6 = map(list_of(integer(0..0xFFFF), length: 8), &List.to_tuple/1)

    near4 =
      gen(
        all(
          {{a, b, _, _}, _length} <-
            member_of(Enum.take(@private, 4) ++ @shared ++ [{{127, 0, 0, 0}, 8}]),
          da <- integer(-1..1),
          db <- integer(-65..65),
          c <- byte(),
          d <- byte(),
          do: {a + da, Integer.mod(b + db, 256), c, d}
        )
      )

    near6 = map({integer(0xFBFE..0xFE01), any6}, fn {first, rest} -> put_elem(rest, 0, first) end)
    one_of([any4, near4, any6, near6])
  end

  property "an address is of a kind exactly if it is in one of its ranges" do
    check all(address <- address(), max_runs: 1000) do
      expected =
        cond do
          in?(address, @loopback) -> :loopback
          in?(address, @private) -> :private
          in?(address, @shared) -> :shared
          true -> :other
        end

      assert Address.kind(address) == expected
    end
  end

  test "what isn't an address is none" do
    for term <- [
          nil,
          :any,
          :loopback,
          :network,
          "10.0.0.1",
          ~c"10.0.0.1",
          {10, 0, 0},
          {10, 0, 0, 256},
          {10, 0, 0, -1},
          {127, 0, 0, 256},
          {:local, "x"},
          {10, :a, 0, 0},
          {0xFC00, 0, 0, 0, 0, 0, 0, 0x10000}
        ] do
      assert Address.kind(term) == :other
    end
  end

  property "only loopback or a private address of this machine can be listened on" do
    check all(wanted <- address(), others <- list_of(address()), mine? <- boolean()) do
      own = if mine?, do: [wanted | others], else: List.delete(others, wanted)

      case {Address.kind(wanted), mine?} do
        {:loopback, _} ->
          assert Address.to_listen_on(wanted, own) == {:ok, wanted}

        {:other, _} ->
          assert Address.to_listen_on(wanted, own) == {:error, {:not_private, wanted}}

        {_network, true} ->
          assert Address.to_listen_on(wanted, own) == {:ok, wanted}

        {_network, false} ->
          assert Address.to_listen_on(wanted, own) == {:error, {:not_this_machine, wanted}}
      end
    end
  end

  property "the machine's own is taken only if exactly one private one fits, and never a shared one" do
    check all(own <- list_of(address())) do
      [private, shared] =
        for ranges <- [@private, @shared],
            do: own |> Enum.filter(&in?(&1, ranges)) |> Enum.uniq()

      expected =
        case {private, shared} do
          {[one], _shared} -> {:ok, one}
          {[], []} -> {:error, :no_private_address}
          _several -> {:error, {:choose_address, Enum.sort(private ++ shared)}}
        end

      assert Address.to_listen_on(:network, own) == expected
    end
  end

  test "a shared address is named, not taken, also if it is the only one" do
    tailscale = {100, 101, 102, 103}
    assert Address.to_listen_on(:network, [tailscale]) == {:error, {:choose_address, [tailscale]}}
    assert Address.to_listen_on(tailscale, [tailscale]) == {:ok, tailscale}
    refute Address.caller?(tailscale, {192, 168, 1, 2})
    refute Address.caller?({192, 168, 1, 2}, tailscale)
    assert Address.caller?({100, 64, 0, 1}, tailscale)
  end

  property "one machine is one IPv4 address or one IPv6 network of 64 bits" do
    check all(one <- address(), bits <- integer(0..128), rest <- binary(length: 16)) do
      <<start::bitstring-size(^bits), _::bitstring>> = <<bits(one)::binary, 0::128>>
      size = bit_size(bits(one))
      <<other::bitstring-size(^size), _::bitstring>> = <<start::bitstring, rest::binary>>
      same_bits = if size == 32, do: 32, else: 64

      assert Address.machine(one) == Address.machine(address_of(other)) ==
               (binary_part_bits(bits(one), same_bits) == binary_part_bits(other, same_bits))
    end
  end

  defp address_of(<<a, b, c, d>>), do: {a, b, c, d}
  defp address_of(bits), do: List.to_tuple(for <<part::16 <- bits>>, do: part)

  property "a caller has to be on the same kind of network, and never on the internet" do
    check all(caller <- address(), own <- address()) do
      assert Address.caller?(caller, own) ==
               Enum.any?([@private, @shared, @loopback], &(in?(caller, &1) and in?(own, &1)))
    end
  end

  property "an address is read back as it is written, with a port and without" do
    check all(ip <- address(), port <- integer(1..65_535), default <- member_of([port, 4051])) do
      text = Address.to_text({ip, port}, default)
      assert Address.parse(text, default) == {:ok, {ip, port}}
    end
  end

  property "any text is an address or an error" do
    part =
      member_of(["1", "192.168.1.20", ":", "::", "[", "]", "fd00::1", "%eth0", " ", "é", "70000"])

    check all(text <- one_of([string(:printable), binary(), map(list_of(part), &Enum.join/1)])) do
      case Address.parse(text, 4051) do
        {:ok, {ip, port}} -> assert :inet.is_ip_address(ip) and port in 1..65_535
        :error -> :ok
      end
    end
  end

  test "an address is read as people write it" do
    v6 = {0xFD00, 0, 0, 0, 0, 0, 0, 1}

    for {text, expected} <- [
          {"192.168.1.20", {:ok, {{192, 168, 1, 20}, 4051}}},
          {"192.168.1.20:80", {:ok, {{192, 168, 1, 20}, 80}}},
          {"fd00::1", {:ok, {v6, 4051}}},
          {"[fd00::1]", {:ok, {v6, 4051}}},
          {"[fd00::1]:80", {:ok, {v6, 80}}},
          {"192.168.1", :error},
          {"192.168.1.20:0", :error},
          {"192.168.1.20:65536", :error},
          {"192.168.1.20:", :error},
          {"studio-pc", :error},
          {"fe80::1%eth0", :error},
          {"", :error}
        ] do
      assert {text, Address.parse(text, 4051)} == {text, expected}
    end
  end

  test "this machine's addresses have loopback among them" do
    assert {127, 0, 0, 1} in Address.own()
  end
end
