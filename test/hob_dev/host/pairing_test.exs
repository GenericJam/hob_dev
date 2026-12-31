defmodule HobDev.Host.PairingTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Host.Pairing
  alias HobDev.Push.Srp

  @minutes 60_000
  @right <<1::256>>
  @wrong <<2::256>>

  # What a pairing has to be, said without the code: one time, in time, five tries.
  defp expected([], _now, _tries), do: 0

  defp expected([{wait, right?} | rest], now, tries) do
    now = now + wait

    cond do
      now >= 5 * @minutes or tries == 0 -> 0
      right? -> 1
      true -> expected(rest, now, tries - 1)
    end
  end

  property "a pairing accepts at most one proof: the first right one of five within five minutes" do
    attempt = {integer(0..2) |> map(&(&1 * @minutes)), boolean()}
    %{id: id} = open = Pairing.open("ivory-tunnel-goat", 0)

    check all(attempts <- list_of(attempt, max_length: 8)) do
      {accepted, _pairing, _now} =
        Enum.reduce(attempts, {0, open, 0}, fn {wait, right?}, {accepted, pairing, now} ->
          now = now + wait
          proof = if right?, do: @right, else: @wrong

          case Pairing.check(pairing, id, @right, proof, now) do
            {:ok, pairing} -> {accepted + 1, pairing, now}
            {{:error, _refusal}, pairing} -> {accepted, pairing, now}
          end
        end)

      assert accepted == expected(attempts, 0, 5)
    end
  end

  test "each refusal says why" do
    %{id: id} = open = Pairing.open("ivory-tunnel-goat", 0)

    assert {{:error, :wrong_words}, four_left} = Pairing.check(open, id, @right, @wrong, 1)

    assert Pairing.check(four_left, id, @right, @right, 5 * @minutes) ==
             {{:error, :time_over}, nil}

    assert Pairing.check(nil, id, @right, @right, 1) == {{:error, :no_pairing}, nil}
  end

  test "an exchange that began with other words is refused, and uses up no try" do
    before = Pairing.open("ivory-tunnel-goat", 0)
    open = Pairing.open("ivory-tunnel-goat", 0)

    for proof <- [@right, @wrong] do
      assert Pairing.check(open, before.id, @right, proof, 1) == {{:error, :other_words}, open}
    end
  end

  test "it is open until its time is up" do
    pairing = Pairing.open("ivory-tunnel-goat", 0)
    assert Pairing.open?(pairing, 5 * @minutes - 1)
    assert Pairing.time_left(pairing, 2 * @minutes) == 3 * @minutes
    assert Pairing.time_left(pairing, 6 * @minutes) == 0
    refute Pairing.open?(pairing, 5 * @minutes)
    refute Pairing.open?(nil, 0)
  end

  test "neither the words nor what they could be found from can be printed" do
    pairing = Pairing.open("ivory-tunnel-goat", 0)
    verifier = Srp.verifier("ivory-tunnel-goat", pairing.salt)
    assert pairing.verifier.() == verifier

    for text <- [
          inspect(pairing, limit: :infinity),
          :io_lib.format(~c"~tp ~w", [pairing, pairing])
        ] do
      text = text |> IO.chardata_to_string() |> String.replace(~r/\s/, "")
      # Proves that the rest is there.
      assert text =~ "#{pairing.closes_at}"
      refute text =~ "ivory"
      refute text =~ verifier |> :binary.bin_to_list() |> Enum.take(20) |> Enum.join(",")
    end
  end
end
