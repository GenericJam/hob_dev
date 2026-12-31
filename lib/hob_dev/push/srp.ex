defmodule HobDev.Push.Srp do
  @moduledoc """
  SRP-6a: two machines find out whether they were given the same words, and neither tells the other, or
  anyone listening, anything a guess could be checked against (RFC 5054, RFC 2945).

  Whoever takes part with a wrong guess learns that this one guess was wrong. Whoever only listens learns
  nothing. Both proofs are made over the certificates of both machines as each of them saw them in the TLS
  handshake. So someone in the middle, who has to show certificates of their own, can't pass a proof on.

  After `MobPair.Srp` of mob_pair (GenericJam, MIT). What differs is the text the proofs are made over:

  - the group is RFC 5054's of 2048 bits: `N`, and `g` = 2;
  - `x` = SHA-256(salt, SHA-256("hob_dev:" words)), and `v` = g^x mod N;
  - `k` = SHA-1(N, PAD(g)) and `u` = SHA-1(PAD(A), PAD(B)), as in RFC 5054;
  - `a` and `b` are 32 random bytes; A = g^a and B = k·v + g^b, both mod N;
  - the key is SHA-256(PAD(S)), where PAD adds zeros in front up to the length of N;
  - the proofs are HMAC-SHA-256 with that key.

  A value of the other side that is 0 mod N is refused, and so is `u` = 0: with these the key would be
  known without the words. The functions that take a group exist for the test vectors in the RFC.
  """

  @n Base.decode16!(
       "AC6BDB41324A9A9BF166DE5E1389582FAF72B6651987EE07FC3192943DB56050A37329CBB4A099ED" <>
         "8193E0757767A13DD52312AB4B03310DCD7F48A9DA04FD50E8083969EDB767B0CF6095179A163AB3" <>
         "661A05FBD5FAAAE82918A9962F0B93B855F97993EC975EEAA80D740ADBF4FF747359D041D5C33EA7" <>
         "1D281E446B14773BCA97B43A23FB801676BD207A436C6481F1D2B9078717461A5B9D32E688F87748" <>
         "544523B524B0D57D5EA77A2775D2ECFA032CFBDBF52FB3786160279004E57AE6AF874E7303CE5329" <>
         "9CCC041C7BC308D82A5698F3A8D0C38271AE35F8E9DBFBB694B5C803D89F7AE435DE236D525F5475" <>
         "9B65E372FCD68EF20FA7111F9E4AFF73"
     )

  @type group :: {n :: binary(), g :: binary()}
  @type keys :: {public :: binary(), private :: binary()}

  @typedoc "The certificates' fingerprints as the maker of a proof saw them, and both public values."
  @type exchange :: %{host: String.t(), client: String.t(), a: binary(), b: binary()}

  @doc "The group both sides use."
  @spec group() :: group()
  def group, do: {@n, <<2>>}

  @doc "The length of a public value on the wire."
  @spec public_size() :: pos_integer()
  def public_size, do: byte_size(@n)

  @doc "A salt for `verifier/2`."
  @spec new_salt() :: <<_::128>>
  def new_salt, do: :crypto.strong_rand_bytes(16)

  @doc "What the host keeps instead of the words."
  @spec verifier(String.t(), binary()) :: binary()
  def verifier(words, salt), do: verifier_of(x(words, salt), group())

  @doc "New keys for the client. The public one is `A`."
  @spec client_keys() :: keys()
  def client_keys, do: client_keys(random(), group())

  @doc "New keys for the host. The public one is `B`."
  @spec host_keys(binary()) :: keys()
  def host_keys(verifier), do: host_keys(random(), verifier, group())

  @doc "The client's key for its proofs, from the words, the host's salt, its own keys and `B`."
  @spec client_key(String.t(), binary(), keys(), binary()) :: {:ok, binary()} | :error
  def client_key(words, salt, keys, b) do
    with {:ok, secret} <- client_secret(x(words, salt), keys, b, group()),
         do: {:ok, :crypto.hash(:sha256, secret)}
  end

  @doc "The host's key for its proofs, from the verifier, its own keys and `A`."
  @spec host_key(binary(), keys(), binary()) :: {:ok, binary()} | :error
  def host_key(verifier, keys, a) do
    with {:ok, secret} <- host_secret(verifier, keys, a, group()),
         do: {:ok, :crypto.hash(:sha256, secret)}
  end

  @doc "Shows that the client has the key. The label it gives itself is covered too."
  @spec client_proof(binary(), exchange(), String.t()) :: <<_::256>>
  def client_proof(key, exchange, label), do: proof(key, "client", exchange, label)

  @doc "Shows that the host has the key, in answer to `client_proof`."
  @spec host_proof(binary(), exchange(), <<_::256>>) :: <<_::256>>
  def host_proof(key, exchange, client_proof), do: proof(key, "host", exchange, client_proof)

  # Everything but the last part has a fixed length, so no two exchanges make the same text.
  defp proof(key, side, %{host: host, client: client, a: a, b: b}, last) do
    :crypto.mac(:hmac, :sha256, key, [
      "hob_dev pairing 2 #{side}\0",
      Base.decode16!(host, case: :lower),
      Base.decode16!(client, case: :lower),
      pad(a, @n),
      pad(b, @n),
      last
    ])
  end

  defp x(words, salt),
    do: :crypto.hash(:sha256, [salt, :crypto.hash(:sha256, ["hob_dev:", words])])

  defp random, do: :crypto.strong_rand_bytes(32)

  @doc "`v` for a given `x`."
  @spec verifier_of(binary(), group()) :: binary()
  def verifier_of(x, {n, g}), do: g |> :crypto.mod_pow(x, n) |> pad(n)

  @doc "The client's keys for a given `a`."
  @spec client_keys(binary(), group()) :: keys()
  def client_keys(a, {n, g}) do
    {public, ^a} = :crypto.generate_key(:srp, {:user, [g, n, :"6a"]}, a)
    {pad(public, n), a}
  end

  @doc "The host's keys for a given `b`."
  @spec host_keys(binary(), binary(), group()) :: keys()
  def host_keys(b, verifier, {n, g}) do
    {public, ^b} = :crypto.generate_key(:srp, {:host, [verifier, g, n, :"6a"]}, b)
    {pad(public, n), b}
  end

  @doc "The client's premaster secret, `S`."
  @spec client_secret(binary(), keys(), binary(), group()) :: {:ok, binary()} | :error
  def client_secret(x, {a, _private} = keys, b, {n, g}) do
    with :ok <- check_public(b, n),
         {:ok, u} <- u(a, b, n) do
      {:ok, :srp |> :crypto.compute_key(b, keys, {:user, [x, n, g, :"6a", u]}) |> pad(n)}
    end
  end

  @doc "The host's premaster secret, `S`."
  @spec host_secret(binary(), keys(), binary(), group()) :: {:ok, binary()} | :error
  def host_secret(verifier, {b, _private} = keys, a, {n, _g}) do
    with :ok <- check_public(a, n),
         {:ok, u} <- u(a, b, n) do
      {:ok, :srp |> :crypto.compute_key(a, keys, {:host, [verifier, n, :"6a", u]}) |> pad(n)}
    end
  end

  @doc """
  Whether a public value of the other side may be used. It is quick, and everything else here isn't: a host
  asks this first.
  """
  @spec public?(binary()) :: boolean()
  def public?(value), do: check_public(value, @n) == :ok

  # Of the right length and between 1 and N - 1, so that it isn't 0 mod N.
  defp check_public(value, n) do
    if byte_size(value) == byte_size(n) and value < n and value != pad(<<>>, n),
      do: :ok,
      else: :error
  end

  defp u(a, b, n) do
    case :crypto.hash(:sha, [pad(a, n), pad(b, n)]) do
      <<0::160>> -> :error
      u -> {:ok, u}
    end
  end

  defp pad(value, n), do: <<0::size((byte_size(n) - byte_size(value)) * 8), value::binary>>
end
