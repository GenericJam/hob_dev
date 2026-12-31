defmodule HobDev.Push.SrpTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Push.Srp
  alias HobDev.TestSupport.PushGenerators

  @words "ivory-tunnel-goat"
  @host String.duplicate("aa", 32)
  @client String.duplicate("bb", 32)

  defp hex(text), do: text |> String.replace(~r/\s/, "") |> Base.decode16!()

  # Both sides of one exchange, each with the words it was given.
  defp exchange(host_words, client_words) do
    salt = Srp.new_salt()
    verifier = Srp.verifier(host_words, salt)
    {a, _private} = client_keys = Srp.client_keys()
    {b, _private} = host_keys = Srp.host_keys(verifier)
    {:ok, host_key} = Srp.host_key(verifier, host_keys, a)
    {:ok, client_key} = Srp.client_key(client_words, salt, client_keys, b)
    seen = %{host: @host, client: @client, a: a, b: b}
    %{host_key: host_key, client_key: client_key, seen: seen, host_keys: host_keys, salt: salt}
  end

  # RFC 5054, appendix B, with the group of 1024 bits from appendix A. It makes `x` with SHA-1, so `x` is
  # given here; everything after it is the code that is used.
  test "gives the values of RFC 5054" do
    n =
      hex("""
      EEAF0AB9 ADB38DD6 9C33F80A FA8FC5E8 60726187 75FF3C0B 9EA2314C 9C256576 D674DF74 96EA81D3 383B4813
      D692C6E0 E0D5D8E2 50B98BE4 8E495C1D 6089DAD1 5DC7D7B4 6154D6B6 CE8EF4AD 69B15D49 82559B29 7BCF1885
      C529F566 660E57EC 68EDBC3C 05726CC0 2FD4CBF4 976EAA9A FD5138FE 8376435B 9FC61D2F C0EB06E3
      """)

    group = {n, <<2>>}
    x = hex("94B7555A ABE9127C C58CCF49 93DB6CF8 4D16C124")
    a = hex("60975527 035CF2AD 1989806F 0407210B C81EDC04 E2762A56 AFD529DD DA2D4393")
    b = hex("E487CB59 D31AC550 471E81F0 0F6928E0 1DDA08E9 74A004F4 9E61F5D1 05284D20")

    verifier = Srp.verifier_of(x, group)

    assert verifier ==
             hex("""
             7E273DE8 696FFC4F 4E337D05 B4B375BE B0DDE156 9E8FA00A 9886D812 9BADA1F1 822223CA 1A605B53
             0E379BA4 729FDC59 F105B478 7E5186F5 C671085A 1447B52A 48CF1970 B4FB6F84 00BBF4CE BFBB1681
             52E08AB5 EA53D15C 1AFF87B2 B9DA6E04 E058AD51 CC72BFC9 033B564E 26480D78 E955A5E2 9E7AB245
             DB2BE315 E2099AFB
             """)

    {public_a, ^a} = client_keys = Srp.client_keys(a, group)

    assert public_a ==
             hex("""
             61D5E490 F6F1B795 47B0704C 436F523D D0E560F0 C64115BB 72557EC4 4352E890 3211C046 92272D8B
             2D1A5358 A2CF1B6E 0BFCF99F 921530EC 8E393561 79EAE45E 42BA92AE ACED8251 71E1E8B9 AF6D9C03
             E1327F44 BE087EF0 6530E69F 66615261 EEF54073 CA11CF58 58F0EDFD FE15EFEA B349EF5D 76988A36
             72FAC47B 0769447B
             """)

    {public_b, ^b} = host_keys = Srp.host_keys(b, verifier, group)

    assert public_b ==
             hex("""
             BD0C6151 2C692C0C B6D041FA 01BB152D 4916A1E7 7AF46AE1 05393011 BAF38964 DC46A067 0DD125B9
             5A981652 236F99D9 B681CBF8 7837EC99 6C6DA044 53728610 D0C6DDB5 8B318885 D7D82C7F 8DEB75CE
             7BD4FBAA 37089E6F 9C6059F3 88838E7A 00030B33 1EB76840 910440B1 B27AAEAE EB4012B7 D7665238
             A8E3FB00 4B117B58
             """)

    secret =
      hex("""
      B0DC82BA BCF30674 AE450C02 87745E79 90A3381F 63B387AA F271A10D 233861E3 59B48220 F7C4693C 9AE12B0A
      6F67809F 0876E2D0 13800D6C 41BB59B6 D5979B5C 00A172B4 A2A5903A 0BDCAF8A 709585EB 2AFAFA8F 3499B200
      210DCC1F 10EB3394 3CD67FC8 8A2F39A4 BE5BEC4E C0A3212D C346D7E4 74B29EDE 8A469FFE CA686E5A
      """)

    assert Srp.client_secret(x, client_keys, public_b, group) == {:ok, secret}
    assert Srp.host_secret(verifier, host_keys, public_a, group) == {:ok, secret}
  end

  # What a listener has of the words is B = k*v + g^b. If g made only some of the numbers below N, a guess
  # at v could be ruled out by B - k*v not being one of them. As 2 makes all of them, every guess fits.
  test "the group is a safe prime of 2048 bits, and 2 makes every number in it" do
    {n, <<2>> = g} = Srp.group()
    prime = :binary.decode_unsigned(n)
    half = div(prime - 1, 2)

    # OTP has the same number, for TLS.
    assert {g, n} == :ssl_srp_primes.get_srp_params(:srp_2048)
    assert bit_size(n) == 2048 and binary_part(n, 0, 1) >= <<128>>
    assert probably_prime?(prime) and probably_prime?(half)

    # The order of 2 divides 2 * half, so it is one of 1, 2, half and 2 * half.
    assert power(2, half, prime) == prime - 1
    assert power(2, 2, prime) != 1
  end

  defp power(base, exponent, modulus),
    do: base |> :crypto.mod_pow(exponent, modulus) |> :binary.decode_unsigned()

  defp probably_prime?(number) do
    Enum.all?([2, 3, 5, 7, 11, 13, 17, 19], fn base ->
      # Euler's test: for a prime this is 1 or -1.
      power(base, div(number - 1, 2), number) in [1, number - 1]
    end)
  end

  property "the same words give both sides the same key, and other words don't" do
    words = string(?a..?z, min_length: 1, max_length: 20)

    check all(one <- words, other <- words, max_runs: 25) do
      result = exchange(one, other)
      assert result.host_key == result.client_key == (one == other)
    end
  end

  property "a proof fits only what it was made over" do
    %{host_key: key, seen: seen} = exchange(@words, @words)

    change =
      one_of([
        {member_of([:host, :client]), PushGenerators.fingerprint()},
        {member_of([:a, :b]), binary(length: Srp.public_size())}
      ])

    client_proof = Srp.client_proof(key, seen, "laptop")
    host_proof = Srp.host_proof(key, seen, client_proof)

    check all({part, value} <- change, label <- PushGenerators.label(), label != "laptop") do
      changed = %{seen | part => value}
      refute Srp.client_proof(key, changed, "laptop") == client_proof
      refute Srp.host_proof(key, changed, client_proof) == host_proof
      refute Srp.client_proof(key, seen, label) == client_proof
    end

    # One side's proof is never the other's, also not over the same bytes.
    refute Srp.host_proof(key, seen, "laptop") == client_proof
    refute Srp.host_proof(key, seen, <<0::256>>) == host_proof
  end

  # With these, S is 0 whatever the words are, and anyone could make the proofs.
  test "values that would make the key known are refused" do
    {n, _g} = Srp.group()
    salt = Srp.new_salt()
    verifier = Srp.verifier(@words, salt)
    size = Srp.public_size()

    for value <- [
          <<0::size(size * 8)>>,
          n,
          <<255::8, 0::size((size - 1) * 8)>>,
          "",
          <<0>>,
          <<5>>,
          n <> <<0>>
        ] do
      assert Srp.host_key(verifier, Srp.host_keys(verifier), value) == :error
      assert Srp.client_key(@words, salt, Srp.client_keys(), value) == :error
    end
  end

  # A false target has to choose its B, and with it one guess. The client's proof tells it whether that was
  # right, and nothing about the others: the right words, tried afterwards, don't fit either.
  test "a false target can check the one guess it made beforehand, and no other" do
    salt = Srp.new_salt()
    guess = Srp.verifier("acid-acid-acid", salt)
    {b, _private} = keys = Srp.host_keys(guess)
    {a, _private} = client_keys = Srp.client_keys()
    seen = %{host: @host, client: @client, a: a, b: b}

    proof = fn words ->
      {:ok, key} = Srp.client_key(words, salt, client_keys, b)
      Srp.client_proof(key, seen, "laptop")
    end

    check = fn words, proof ->
      {:ok, key} = Srp.host_key(Srp.verifier(words, salt), keys, a)
      Srp.client_proof(key, seen, "laptop") == proof
    end

    assert check.("acid-acid-acid", proof.("acid-acid-acid"))
    refute check.("acid-acid-acid", proof.(@words))
    refute check.(@words, proof.(@words))
  end

  # Everything rests on these. Who knows a or b can try all words on a recording.
  test "the private values and the salt are drawn anew each time, in all their bits" do
    verifier = Srp.verifier(@words, Srp.new_salt())

    for {draw, bits} <- [
          {fn -> elem(Srp.client_keys(), 1) end, 256},
          {fn -> elem(Srp.host_keys(verifier), 1) end, 256},
          {&Srp.new_salt/0, 128}
        ] do
      drawn = for _nth <- 1..64, do: for(<<bit::1 <- draw.()>>, do: bit)
      assert Enum.uniq(drawn) == drawn

      # Each bit is 0 in some and 1 in others. By chance one isn't once in 10^16 runs.
      places = Enum.zip_with(drawn, & &1)
      assert Enum.count(places) == bits
      assert Enum.all?(places, &(Enum.uniq(&1) |> Enum.count() == 2))
    end

    # Without the salt one list of all verifiers would do for every pairing.
    refute Srp.verifier(@words, Srp.new_salt()) == Srp.verifier(@words, Srp.new_salt())
  end

  # What a listener would have without TLS, of pairings with the right words. For the right guess
  # B - k*v is g^b. If g made only squares, this would find the words in a few recordings.
  test "in recordings of successful pairings the right words look like any others" do
    {n, g} = Srp.group()
    prime = :binary.decode_unsigned(n)

    k =
      :crypto.hash(:sha, [n, <<0::size((byte_size(n) - 1) * 8)>>, g]) |> :binary.decode_unsigned()

    recordings =
      for _nth <- 1..128 do
        %{salt: salt, seen: seen, host_key: key, client_key: key, host_keys: keys} =
          exchange(@words, @words)

        %{salt: salt, seen: seen, keys: keys, proof: Srp.client_proof(key, seen, "laptop")}
      end

    squares = fn words ->
      Enum.count(recordings, fn %{salt: salt, seen: %{b: b}} ->
        v = words |> Srp.verifier(salt) |> :binary.decode_unsigned()

        power(Integer.mod(:binary.decode_unsigned(b) - k * v, prime), div(prime - 1, 2), prime) ==
          1
      end)
    end

    wrong = ["acid-acid-acid", "ivory-tunnel-gold", "zone-zebra-yellow"]
    # 64 expected; 40 off is seven standard deviations.
    for words <- [@words | wrong], do: assert(squares.(words) in 24..104)

    # That a guess can be checked at all, by who has b.
    fits? = fn words, %{salt: salt, seen: seen, keys: keys, proof: proof} ->
      {:ok, key} = Srp.host_key(Srp.verifier(words, salt), keys, seen.a)
      Srp.client_proof(key, seen, "laptop") == proof
    end

    assert Enum.all?(recordings, &fits?.(@words, &1))
    for words <- wrong, do: refute(Enum.any?(recordings, &fits?.(words, &1)))
  end
end
