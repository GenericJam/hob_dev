defmodule HobDev.Push.BeamFile do
  @moduledoc """
  Reads what a push needs to know from a compiled module without loading it.

  `:beam_lib` does this too, but not for bytes from another machine. It raises on some damaged
  modules, and to list what a module imports it makes an atom of every name in it, which the VM never
  frees. This makes no atoms, and gives an error for anything that isn't a whole module.

  It can't tell whether the code in a module is sound. Nothing can but the compiler that wrote it: see
  `HobDev.Host.Loader`.
  """

  # With the two that are read here, the chunks every module has.
  @also_needed ["Code", "ExpT", "StrT"]

  # In characters. The VM raises when asked for a longer one.
  @longest_atom 255

  @doc """
  The module's `name`, its `chunks` by their four letters, how many `atoms` loading it can add, and
  whether it is `native?`: whether it calls `:erlang.load_nif/2`.
  """
  @spec read(binary()) ::
          {:ok,
           %{
             name: String.t(),
             chunks: %{String.t() => binary()},
             atoms: pos_integer(),
             native?: boolean()
           }}
          | {:error, :not_a_module}
  def read(<<"FOR1", size::32, "BEAM", rest::binary>>) when size == byte_size(rest) + 4 do
    with {:ok, chunks} <- chunks(rest, %{}),
         %{"AtU8" => <<count::signed-32, table::binary>>, "ImpT" => imports} <- chunks,
         true <- Enum.all?(@also_needed, &is_map_key(chunks, &1)),
         {:ok, [name | _names] = atoms} <- atoms(table, count, []),
         {:ok, native?} <- calls_load_nif(imports, atoms) do
      {:ok, %{name: name, chunks: chunks, atoms: length(atoms), native?: native?}}
    else
      _damaged -> {:error, :not_a_module}
    end
  end

  def read(_other), do: {:error, :not_a_module}

  # Each chunk is padded to four bytes. A second one with the same letters would leave open which of
  # them the VM reads.
  defp chunks(<<>>, chunks), do: {:ok, chunks}

  defp chunks(<<id::binary-size(4), size::32, rest::binary>>, chunks)
       when not is_map_key(chunks, id) do
    padding = Integer.mod(-size, 4)

    case rest do
      <<data::binary-size(^size), _zeros::binary-size(^padding), rest::binary>> ->
        chunks(rest, Map.put(chunks, id, data))

      _too_short ->
        :error
    end
  end

  defp chunks(_damaged, _chunks), do: :error

  # OTP 28 and later write the number of atoms as a negative one, and lengths that can take two
  # bytes. Modules compiled by an earlier release still load.
  defp atoms(<<>>, 0, atoms), do: {:ok, Enum.reverse(atoms)}

  defp atoms(<<size::4, 0::1, _tag::3, rest::binary>>, count, atoms) when count < 0,
    do: atom(rest, size, count + 1, atoms)

  defp atoms(<<high::3, 1::2, _tag::3, low, rest::binary>>, count, atoms) when count < 0,
    do: atom(rest, high * 256 + low, count + 1, atoms)

  defp atoms(<<size, rest::binary>>, count, atoms) when count > 0,
    do: atom(rest, size, count - 1, atoms)

  defp atoms(_damaged, _count, _atoms), do: :error

  defp atom(table, size, count, atoms) do
    with <<atom::binary-size(^size), rest::binary>> <- table,
         true <- String.valid?(atom) and String.length(atom) <= @longest_atom do
      atoms(rest, count, [atom | atoms])
    else
      _damaged -> :error
    end
  end

  # An import is three numbers: which atom is the module, which the function, and the arity.
  defp calls_load_nif(<<count::32, imports::binary>>, atoms)
       when byte_size(imports) == count * 12 do
    module = Enum.find_index(atoms, &(&1 == "erlang"))
    function = Enum.find_index(atoms, &(&1 == "load_nif"))

    native? =
      module != nil and function != nil and
        <<module + 1::32, function + 1::32, 2::32>> in for(<<import::binary-size(12) <- imports>>,
          do: import
        )

    {:ok, native?}
  end

  defp calls_load_nif(_damaged, _atoms), do: :error
end
