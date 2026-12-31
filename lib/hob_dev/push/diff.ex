defmodule HobDev.Push.Diff do
  @moduledoc """
  What to send and what to delete so that a target has the modules this machine has.

  A module of the target's own build can be replaced but not deleted: its file is there, and the VM would
  load it again. So one that is gone from here is `left`, and named.
  """

  alias HobDev.Push.Manifest

  @enforce_keys [:send, :delete, :left]
  defstruct [:send, :delete, :left]

  @typedoc "The lists are sorted, and no module is in two."
  @type t :: %__MODULE__{send: [String.t()], delete: [String.t()], left: [String.t()]}

  @doc "The steps from what the target has, `old`, to `new`. `built` are those of the target's own build."
  @spec compute(Manifest.t(), Manifest.t(), [String.t()]) :: t()
  def compute(old, new, built) do
    gone = Enum.sort(Map.keys(old) -- Map.keys(new))
    {left, delete} = Enum.split_with(gone, &(&1 in built))

    %__MODULE__{
      send: Enum.sort(for {name, hash} <- new, old[name] != hash, do: name),
      delete: delete,
      left: left
    }
  end

  @doc "`old` without the `deleted` modules and with the `loaded` ones."
  @spec apply_to(Manifest.t(), [String.t()], Manifest.t()) :: Manifest.t()
  def apply_to(old, deleted, loaded), do: old |> Map.drop(deleted) |> Map.merge(loaded)
end
