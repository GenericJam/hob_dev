defmodule HobDev.Host.Pairing do
  @moduledoc """
  The time in which one new machine can ask a target to trust it.

  A pairing takes one machine. It ends when that machine shows the right proof, after five
  wrong ones, or after five minutes, whichever is first. The secret is too long to guess, so the count
  isn't what protects it: five wrong proofs mean that something other than the invited machine is
  calling. It has a cost. Whoever can reach the port can end a pairing by sending five of them, and
  the person at the target has to open another.

  Time is passed in, in milliseconds of `System.monotonic_time/1`.
  """

  alias HobDev.Push.PairingCode

  @minutes_open 5
  @attempts 5

  @enforce_keys [:secret, :closes_at, :attempts_left]
  defstruct @enforce_keys

  @typedoc "`secret` is a function that returns it, so that no log can print it."
  @type t :: %__MODULE__{
          secret: (-> binary()),
          closes_at: integer(),
          attempts_left: pos_integer()
        }

  @doc "Opens a pairing for `secret`."
  @spec open(binary(), integer()) :: t()
  def open(secret, now) do
    %__MODULE__{
      secret: fn -> secret end,
      closes_at: now + :timer.minutes(@minutes_open),
      attempts_left: @attempts
    }
  end

  @doc """
  Checks a `proof` for the key `client`, and returns the pairing that is left, if any. The host has to
  pass the fingerprint the client proved in the TLS handshake, not one it was told.
  """
  @spec check(t() | nil, String.t(), String.t(), binary(), integer()) ::
          {:ok | {:error, String.t()}, t() | nil}
  def check(nil, _host, _client, _proof, _now),
    do: {{:error, "no pairing is open on this machine"}, nil}

  def check(%__MODULE__{closes_at: closes_at}, _host, _client, _proof, now) when now >= closes_at,
    do: {{:error, "this pairing code has expired"}, nil}

  def check(%__MODULE__{attempts_left: left} = pairing, host, client, proof, _now) do
    cond do
      :crypto.hash_equals(PairingCode.proof(pairing.secret.(), host, client), proof) ->
        {:ok, nil}

      left == 1 ->
        {{:error, "wrong pairing code; that was the last attempt, so the pairing is closed"}, nil}

      true ->
        {{:error, "wrong pairing code"}, %{pairing | attempts_left: left - 1}}
    end
  end
end
