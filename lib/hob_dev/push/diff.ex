defmodule HobDev.Push.Diff do
  @moduledoc """
  Computes which modules to send and which to delete between two manifests.

  Modules are compared by their `hash` (the noise-ignoring content hash from
  `HobDev.Push.Manifest`). Both `send` and `delete` are sorted and disjoint.
  """

  alias HobDev.Push.Manifest

  @type t :: %__MODULE__{
          send: [String.t()],
          delete: [String.t()]
        }

  defstruct send: [], delete: []

  @doc "Computes the diff needed to move from `old_manifest` to `new_manifest`."
  @spec compute(Manifest.t(), Manifest.t()) :: t()
  def compute(%Manifest{modules: old_mods}, %Manifest{modules: new_mods}) do
    to_send =
      for {name, %{hash: new_hash}} <- new_mods,
          Map.get(old_mods, name)[:hash] != new_hash,
          do: name

    to_delete =
      for name <- Map.keys(old_mods),
          not Map.has_key?(new_mods, name),
          do: name

    %__MODULE__{
      send: Enum.sort(to_send),
      delete: Enum.sort(to_delete)
    }
  end

  @doc "True when there are no modules to send or delete."
  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{send: [], delete: []}), do: true
  def empty?(%__MODULE__{}), do: false

  @doc """
  Applies `diff` and `sent_entries` (entries for the names in `diff.send`) to
  `old_manifest`. Returns `{:error, {:missing_entries, names}}` if any module
  listed in `diff.send` is absent from `sent_entries`.
  """
  @spec apply_diff(Manifest.t(), t(), %{String.t() => Manifest.entry()}) ::
          {:ok, Manifest.t()} | {:error, {:missing_entries, [String.t()]}}
  def apply_diff(%Manifest{modules: old_mods}, %__MODULE__{send: to_send, delete: to_delete}, sent)
      when is_map(sent) do
    missing = Enum.reject(to_send, &Map.has_key?(sent, &1))

    if missing == [] do
      remaining = Map.drop(old_mods, to_delete)
      updated = Enum.reduce(to_send, remaining, fn name, acc -> Map.put(acc, name, sent[name]) end)
      {:ok, %Manifest{modules: updated}}
    else
      {:error, {:missing_entries, missing}}
    end
  end
end
