defmodule HobDev.Push.PairingCode do
  @moduledoc """
  The one-time code a target shows, which the development machine needs to be trusted by it.

      hob-pair://127.0.0.1:4040/<fingerprint of the target's key>/<secret>

  The fingerprint lets the development machine check that it reached the target and nothing else
  before it says a word. The secret, 128 random bits, shows the target that whoever is calling was
  given the code.
  """

  @secret_bytes 16
  @domain "hob-pair-v1\0"

  @type t :: %{
          address: :inet.ip_address(),
          port: :inet.port_number(),
          fingerprint: String.t(),
          secret: binary()
        }

  @doc "A new secret."
  @spec new_secret() :: binary()
  def new_secret, do: :crypto.strong_rand_bytes(@secret_bytes)

  @doc "Writes the code as text."
  @spec encode(t()) :: String.t()
  def encode(%{address: address, port: port, fingerprint: fingerprint, secret: secret}) do
    host = if tuple_size(address) == 8, do: "[#{:inet.ntoa(address)}]", else: :inet.ntoa(address)
    "hob-pair://#{host}:#{port}/#{fingerprint}/#{Base.encode16(secret, case: :lower)}"
  end

  @doc "Reads a code written by `encode/1`."
  @spec decode(binary()) :: {:ok, t()} | {:error, :invalid_pairing_code}
  def decode(text) when is_binary(text) do
    pattern =
      ~r"\Ahob-pair://(\[[0-9a-f:.]+\]|[0-9.]+):([0-9]{1,5})/([0-9a-f]{64})/([0-9a-f]{32})\z"

    with [host, port, fingerprint, secret] <- Regex.run(pattern, text, capture: :all_but_first),
         {:ok, address} <- parse_address(host),
         port when port in 1..65_535 <- String.to_integer(port) do
      secret = Base.decode16!(secret, case: :lower)
      {:ok, %{address: address, port: port, fingerprint: fingerprint, secret: secret}}
    else
      _no_match -> {:error, :invalid_pairing_code}
    end
  end

  defp parse_address("[" <> host),
    do:
      host
      |> String.trim_trailing("]")
      |> String.to_charlist()
      |> :inet.parse_ipv6strict_address()

  defp parse_address(host), do: host |> String.to_charlist() |> :inet.parse_ipv4strict_address()

  @doc """
  What the development machine sends instead of the secret: an HMAC of both fingerprints.

  It is worth nothing to anyone else, because the target compares it with the key the caller
  proved to hold in the TLS handshake.
  """
  @spec proof(binary(), String.t(), String.t()) :: binary()
  def proof(secret, target_fingerprint, client_fingerprint) do
    :crypto.mac(:hmac, :sha256, secret, [
      @domain,
      Base.decode16!(target_fingerprint, case: :lower),
      Base.decode16!(client_fingerprint, case: :lower)
    ])
  end
end
