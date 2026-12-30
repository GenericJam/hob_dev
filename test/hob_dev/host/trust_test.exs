defmodule HobDev.Host.TrustTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Host.Trust
  alias HobDev.Push.PairingCode
  alias HobDev.TestSupport.{Files, PushGenerators}

  @host String.duplicate("aa", 32)
  @client String.duplicate("bb", 32)
  @minutes 60_000

  defp request(secret, client \\ @client),
    do: {client, PairingCode.proof(secret, @host, client), "laptop"}

  defp role(trust, fingerprint, now) do
    table = :ets.new(:trust, [])
    Trust.publish(trust, table)
    Trust.role(table, fingerprint, now)
  end

  # What a pairing has to be, said without the code: one key, one time, in time, five tries.
  defp expected([], _now, _tries), do: nil

  defp expected([{wait, right?, client} | rest], now, tries) do
    now = now + wait

    cond do
      now >= 5 * @minutes or tries == 0 -> nil
      right? -> client
      true -> expected(rest, now, tries - 1)
    end
  end

  property "a pairing trusts at most one key: the first right one of five within five minutes" do
    attempt = {integer(0..2) |> map(&(&1 * @minutes)), boolean(), PushGenerators.fingerprint()}

    check all(attempts <- list_of(attempt, max_length: 8)) do
      {secret, trust} = Trust.open_pairing(%Trust{}, 0)

      {trust, _now} =
        Enum.reduce(attempts, {trust, 0}, fn {wait, right?, client}, {trust, now} ->
          secret = if right?, do: secret, else: PairingCode.new_secret()
          {_result, trust} = Trust.pair(trust, @host, request(secret, client), now + wait)
          {trust, now + wait}
        end)

      assert Map.keys(trust.peers) == List.wrap(expected(attempts, 0, 5))
    end
  end

  test "each refusal says why" do
    {secret, trust} = Trust.open_pairing(%Trust{}, 0)
    wrong = request(PairingCode.new_secret())

    assert {{:error, "wrong pairing code"}, trust4} = Trust.pair(trust, @host, wrong, 1)
    assert {{:error, expired}, closed} = Trust.pair(trust4, @host, request(secret), 5 * @minutes)
    assert expired =~ "expired"
    assert {{:error, none}, ^closed} = Trust.pair(closed, @host, request(secret), 1)
    assert none =~ "no pairing is open"
  end

  test "a proof made for one key is worth nothing to another" do
    {secret, trust} = Trust.open_pairing(%Trust{}, 0)
    {_client, proof, label} = request(secret)
    thief = String.duplicate("cc", 32)

    assert {{:error, _text}, trust} = Trust.pair(trust, @host, {thief, proof, label}, 1)
    assert trust.peers == %{}
  end

  test "opening a pairing ends the one before" do
    {old, trust} = Trust.open_pairing(%Trust{}, 0)
    {_new, trust} = Trust.open_pairing(trust, 1)
    assert {{:error, "wrong pairing code"}, _trust} = Trust.pair(trust, @host, request(old), 2)
  end

  test "an unknown key may ask to be paired only while the pairing is open" do
    {secret, open} = Trust.open_pairing(%Trust{}, 0)
    {:ok, paired} = Trust.pair(open, @host, request(secret), 1)
    stranger = String.duplicate("cc", 32)

    assert role(%Trust{}, @client, 0) == :unknown
    assert role(open, @client, 5 * @minutes - 1) == :pairing
    assert role(open, @client, 5 * @minutes) == :unknown
    assert role(paired, @client, 1) == :trusted
    assert role(paired, stranger, 1) == :unknown
    assert role(Trust.forget(paired, @client), @client, 1) == :unknown
  end

  test "the secret doesn't show when the trust is printed" do
    {secret, trust} = Trust.open_pairing(%Trust{}, 0)
    refute inspect(trust, limit: :infinity) =~ inspect(secret, limit: :infinity)
    refute inspect(trust) =~ "pairing:"
  end

  describe "the file" do
    setup do
      %{path: Path.join(Files.temp_dir(), "trusted.json")}
    end

    test "that is missing means that nobody is trusted", %{path: path} do
      assert Trust.load(path) == {:ok, %Trust{}}
    end

    property "has the keys but not the pairing that was open", %{path: path} do
      check all(peers <- map_of(PushGenerators.fingerprint(), PushGenerators.label())) do
        {_secret, trust} = Trust.open_pairing(%Trust{peers: peers}, 0)
        assert Trust.save(trust, path) == :ok
        assert Trust.load(path) == {:ok, %Trust{peers: peers}}
        assert Files.mode(path) == 0o600
      end
    end

    test "that is damaged is an error, not an empty list", %{path: path} do
      for text <- [
            "",
            "{",
            "[]",
            ~s({"short": "laptop"}),
            ~s({"#{@client}": 1}),
            ~s({"#{String.upcase(@client)}": "laptop"})
          ] do
        File.write!(path, text)
        assert Trust.load(path) == {:error, {:damaged, path}}
      end
    end

    property "with any bytes gives trusted keys or an error", %{path: path} do
      check all(bytes <- one_of([binary(), string(~c({}[]":,ab01), max_length: 80)])) do
        File.write!(path, bytes)

        case Trust.load(path) do
          {:ok, trust} -> assert trust == %Trust{}
          error -> assert error == {:error, {:damaged, path}}
        end
      end
    end
  end
end
