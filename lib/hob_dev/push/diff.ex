defmodule HobDev.Push.Diff do
  @moduledoc """
  What to send and what to delete so that a target has the modules this machine has.
  """

  alias HobDev.Push.Manifest

  @enforce_keys [:send, :delete]
  defstruct [:send, :delete]

  @typedoc "Both lists are sorted, and no module is in both."
  @type t :: %__MODULE__{send: [String.t()], delete: [String.t()]}

  @doc "The steps from what the target has, `old`, to `new`."
  @spec compute(Manifest.t(), Manifest.t()) :: t()
  def compute(old, new) do
    %__MODULE__{
      send: Enum.sort(for {name, hash} <- new, old[name] != hash, do: name),
      delete: Enum.sort(Map.keys(old) -- Map.keys(new))
    }
  end

  @doc "`old` without the `deleted` modules and with the `loaded` ones."
  @spec apply_to(Manifest.t(), [String.t()], Manifest.t()) :: Manifest.t()
  def apply_to(old, deleted, loaded), do: old |> Map.drop(deleted) |> Map.merge(loaded)
end
