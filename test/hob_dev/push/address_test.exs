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
    {{100, 64, 0, 0}, 10},
    {{0xFC00, 0, 0, 0, 0, 0, 0, 0}, 7}
  ]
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
          {{a, b, _, _}, _length} <- member_of(Enum.take(@private, 5) ++ [{{127, 0, 0, 0}, 8}]),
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

  property "an address is private or loopback exactly if it is in one of the ranges" do
    check all(address <- address(), max_runs: 1000) do
      expected =
        cond do
          in?(address, @loopback) -> :loopback
          in?(address, @private) -> :private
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

        {:private, true} ->
          assert Address.to_listen_on(wanted, own) == {:ok, wanted}

        {:private, false} ->
          assert Address.to_listen_on(wanted, own) == {:error, {:not_this_machine, wanted}}

        {:other, _} ->
          assert Address.to_listen_on(wanted, own) == {:error, {:not_private, wanted}}
      end
    end
  end

  property "the machine's own is taken only if exactly one fits" do
    check all(own <- list_of(address())) do
      case own |> Enum.filter(&in?(&1, @private)) |> Enum.uniq() do
        [] ->
          assert Address.to_listen_on(:network, own) == {:error, :no_private_address}

        [one] ->
          assert Address.to_listen_on(:network, own) == {:ok, one}

        several ->
          assert {:error, {:choose_address, ^several}} =
                   sorted(Address.to_listen_on(:network, own), several)
      end
    end
  end

  defp sorted({:error, {:choose_address, named}}, several) do
    assert named == Enum.sort(several)
    {:error, {:choose_address, several}}
  end

  property "a caller has to be on the same kind of network, and never on the internet" do
    check all(caller <- address(), own <- address()) do
      assert Address.caller?(caller, own) ==
               ((in?(caller, @private) and in?(own, @private)) or
                  (in?(caller, @loopback) and in?(own, @loopback)))
    end
  end

  test "this machine's addresses have loopback among them" do
    assert {127, 0, 0, 1} in Address.own()
  end
end
