defmodule HobDev.Host.Trust do
  @moduledoc """
  Whom a target takes code from: the keys it is paired with, and the pairing that may be open.

  A pairing takes one machine. It ends when that machine shows the right proof, after five
  wrong ones, or after five minutes, whichever is first. The secret is too long to guess, so the count
  isn't what protects it: five wrong proofs mean that something other than the invited machine is
  calling. It has a cost. Whoever can reach the port can end a pairing by sending five of them, and
  the person at the target has to open another.

  Time is passed in, in milliseconds of `System.monotonic_time/1`.
  """

  alias HobDev.Push.{PairingCode, PrivateFile}

  @minutes_open 5
  @attempts 5

  @derive {Inspect, except: [:pairing]}
  defstruct peers: %{}, pairing: nil

  @typedoc "`peers` maps a fingerprint to the name that machine gave itself."
  @type t :: %__MODULE__{
          peers: %{String.t() => String.t()},
          pairing: nil | %{secret: binary(), closes_at: integer(), attempts_left: pos_integer()}
        }

  @type role :: :trusted | :pairing | :unknown

  @doc """
  Reads the trusted keys from `path`; no file means none.

  A damaged file is an error. Taking it for an empty one would drop every paired machine, and the
  next pairing would write that down.
  """
  @spec load(Path.t()) :: {:ok, t()} | {:error, {:damaged | File.posix(), Path.t()}}
  def load(path) do
    case File.read(path) do
      {:ok, text} -> decode(text, path)
      {:error, :enoent} -> {:ok, %__MODULE__{}}
      {:error, reason} -> {:error, {reason, path}}
    end
  end

  defp decode(text, path) do
    with {:ok, %{} = peers} <- JSON.decode(text),
         true <- Enum.all?(peers, &peer?/1) do
      {:ok, %__MODULE__{peers: peers}}
    else
      _damaged -> {:error, {:damaged, path}}
    end
  end

  defp peer?({fingerprint, label}),
    do: fingerprint =~ ~r/\A[0-9a-f]{64}\z/ and is_binary(label)

  @doc "Writes the trusted keys to `path`."
  @spec save(t(), Path.t()) :: :ok | {:error, File.posix()}
  def save(%__MODULE__{peers: peers}, path), do: PrivateFile.write(path, JSON.encode!(peers))

  @doc "Opens a pairing, ending one that was open, and returns its secret."
  @spec open_pairing(t(), integer()) :: {binary(), t()}
  def open_pairing(%__MODULE__{} = trust, now) do
    secret = PairingCode.new_secret()
    closes_at = now + :timer.minutes(@minutes_open)
    pairing = %{secret: secret, closes_at: closes_at, attempts_left: @attempts}
    {secret, %{trust | pairing: pairing}}
  end

  @doc """
  Trusts `client` if `proof` is the one for the open pairing. The host has to pass the fingerprint
  the client proved in the TLS handshake, not one it was told.
  """
  @spec pair(t(), String.t(), {String.t(), binary(), String.t()}, integer()) ::
          {:ok | {:error, String.t()}, t()}
  def pair(%__MODULE__{pairing: nil} = trust, _host, _request, _now),
    do: {{:error, "no pairing is open on this machine"}, trust}

  def pair(%__MODULE__{pairing: %{closes_at: closes_at}} = trust, _host, _request, now)
      when now >= closes_at,
      do: {{:error, "this pairing code has expired"}, %{trust | pairing: nil}}

  def pair(%__MODULE__{pairing: pairing} = trust, host, {client, proof, label}, _now) do
    expected = PairingCode.proof(pairing.secret, host, client)

    cond do
      :crypto.hash_equals(expected, proof) ->
        {:ok, %{trust | peers: Map.put(trust.peers, client, label), pairing: nil}}

      pairing.attempts_left == 1 ->
        {{:error, "wrong pairing code; that was the last attempt, so the pairing is closed"},
         %{trust | pairing: nil}}

      true ->
        pairing = %{pairing | attempts_left: pairing.attempts_left - 1}
        {{:error, "wrong pairing code"}, %{trust | pairing: pairing}}
    end
  end

  @doc "Stops trusting `fingerprint`."
  @spec forget(t(), String.t()) :: t()
  def forget(%__MODULE__{} = trust, fingerprint),
    do: %{trust | peers: Map.delete(trust.peers, fingerprint)}

  @doc """
  Puts what `role/3` needs in `table`, in one row so that a reader never sees half a change.

  TLS handshakes ask for it while the host may be busy loading modules, so they can't ask the host.
  """
  @spec publish(t(), :ets.table()) :: true
  def publish(%__MODULE__{peers: peers, pairing: pairing}, table),
    do: :ets.insert(table, {:trust, peers, pairing && pairing.closes_at})

  @doc "What the key `fingerprint` may do now: anything, ask to be paired, or nothing."
  @spec role(:ets.table(), String.t(), integer()) :: role()
  def role(table, fingerprint, now) do
    [{:trust, peers, closes_at}] = :ets.lookup(table, :trust)

    cond do
      is_map_key(peers, fingerprint) -> :trusted
      closes_at != nil and now < closes_at -> :pairing
      true -> :unknown
    end
  end
end
