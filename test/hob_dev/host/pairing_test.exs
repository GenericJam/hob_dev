defmodule HobDev.Host.PairingTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Host.Pairing
  alias HobDev.Push.PairingCode
  alias HobDev.TestSupport.PushGenerators

  @host String.duplicate("aa", 32)
  @client String.duplicate("bb", 32)
  @minutes 60_000

  defp check(pairing, secret, now, client \\ @client),
    do: Pairing.check(pairing, @host, client, PairingCode.proof(secret, @host, client), now)

  # What a pairing has to be, said without the code: one key, one time, in time, five tries.
  defp expected([], _now, _tries), do: []

  defp expected([{wait, right?, client} | rest], now, tries) do
    now = now + wait

    cond do
      now >= 5 * @minutes or tries == 0 -> []
      right? -> [client]
      true -> expected(rest, now, tries - 1)
    end
  end

  property "a pairing accepts at most one key: the first right one of five within five minutes" do
    attempt = {integer(0..2) |> map(&(&1 * @minutes)), boolean(), PushGenerators.fingerprint()}

    check all(attempts <- list_of(attempt, max_length: 8)) do
      secret = PairingCode.new_secret()

      {accepted, _pairing, _now} =
        Enum.reduce(attempts, {[], Pairing.open(secret, 0), 0}, fn {wait, right?, client},
                                                                   {accepted, pairing, now} ->
          shown = if right?, do: secret, else: PairingCode.new_secret()

          case check(pairing, shown, now + wait, client) do
            {:ok, pairing} -> {[client | accepted], pairing, now + wait}
            {{:error, _text}, pairing} -> {accepted, pairing, now + wait}
          end
        end)

      assert accepted == expected(attempts, 0, 5)
    end
  end

  test "each refusal says why" do
    secret = PairingCode.new_secret()
    open = Pairing.open(secret, 0)

    assert {{:error, "wrong pairing code"}, four_left} = check(open, PairingCode.new_secret(), 1)
    assert {{:error, expired}, nil} = check(four_left, secret, 5 * @minutes)
    assert expired =~ "expired"
    assert {{:error, none}, nil} = check(nil, secret, 1)
    assert none =~ "no pairing is open"
  end

  test "a proof made for one key is worth nothing to another" do
    secret = PairingCode.new_secret()
    proof = PairingCode.proof(secret, @host, @client)
    thief = String.duplicate("cc", 32)

    assert {{:error, _text}, _pairing} =
             Pairing.check(Pairing.open(secret, 0), @host, thief, proof, 1)
  end
end
