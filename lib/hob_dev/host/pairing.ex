defmodule HobDev.Host.Pairing do
  @moduledoc """
  The time in which one new machine can ask a target to trust it.

  A pairing takes one machine. It ends when that machine shows that it was given the words, after five
  wrong proofs, or after five minutes, whichever is first. Nobody can check a guess on his own
  (`HobDev.Push.Srp`), so five are all a stranger has: one chance in 12,800,000. It has a cost. Whoever can
  reach the port can end a pairing by sending five wrong proofs, and the person at the target has to
  open another.

  A try counts when a proof is compared, before the caller is told how that went. Up to then the host has
  sent nothing that depends on the words in a way a guess could be checked against.

  Time is passed in, in milliseconds of `System.monotonic_time/1`.
  """

  alias HobDev.Push.{Protocol, Srp}

  @minutes_open 5
  @attempts 5

  @enforce_keys [:id, :salt, :verifier, :closes_at, :attempts_left]
  defstruct @enforce_keys

  @typedoc """
  `verifier` is a function that returns it, so that no log can print it: the words can be found from it, by
  trying them all. `id` tells this pairing from the one before.
  """
  @type t :: %__MODULE__{
          id: reference(),
          salt: binary(),
          verifier: (-> binary()),
          closes_at: integer(),
          attempts_left: pos_integer()
        }

  @doc "Opens a pairing for `words`. They aren't kept."
  @spec open(String.t(), integer()) :: t()
  def open(words, now) do
    salt = Srp.new_salt()
    verifier = Srp.verifier(words, salt)

    %__MODULE__{
      id: make_ref(),
      salt: salt,
      verifier: fn -> verifier end,
      closes_at: now + :timer.minutes(@minutes_open),
      attempts_left: @attempts
    }
  end

  @doc "How long a pairing is still open, in milliseconds."
  @spec time_left(t(), integer()) :: non_neg_integer()
  def time_left(pairing, now), do: max(pairing.closes_at - now, 0)

  @doc "Whether a pairing is open."
  @spec open?(t() | nil, integer()) :: boolean()
  def open?(pairing, now), do: pairing != nil and now < pairing.closes_at

  @doc """
  Compares the proof a caller sent with the one it should have, and returns the pairing that is left, if
  any. `id` is that of the pairing the exchange began with. If another has been opened since, nothing is
  compared, so nothing counts.
  """
  @spec check(t() | nil, reference(), binary(), binary(), integer()) ::
          {:ok | {:error, Protocol.refusal()}, t() | nil}
  def check(nil, _id, _expected, _proof, _now),
    do: {{:error, :no_pairing}, nil}

  def check(%__MODULE__{closes_at: closes_at}, _id, _expected, _proof, now) when now >= closes_at,
    do: {{:error, :time_over}, nil}

  def check(%__MODULE__{id: open} = pairing, id, _expected, _proof, _now) when id != open,
    do: {{:error, :other_words}, pairing}

  def check(%__MODULE__{attempts_left: left} = pairing, _id, expected, proof, _now) do
    cond do
      :crypto.hash_equals(expected, proof) ->
        {:ok, nil}

      left == 1 ->
        {{:error, :last_try}, nil}

      true ->
        {{:error, :wrong_words}, %{pairing | attempts_left: left - 1}}
    end
  end
end
