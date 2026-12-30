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

  # Where the VM finds terms in a module, besides its literals.
  @terms ["Attr", "CInf", "Meta"]

  # In characters. The VM raises when asked for a longer one.
  @longest_atom 255

  @doc """
  The module's `name`, its `chunks` by their four letters, the names of the `atoms` it brings, and
  whether it is `native?`: whether it calls `:erlang.load_nif/2`.

  The atoms are those in its table, in its literals, and in what `module_info/1` returns. Atoms that its
  code makes when it runs can't be known. Modules compiled by OTP 27 or earlier, which wrote the table
  and the literals in another way, are an error.
  """
  @spec read(binary()) ::
          {:ok,
           %{
             name: String.t(),
             chunks: %{String.t() => binary()},
             atoms: MapSet.t(String.t()),
             native?: boolean()
           }}
          | {:error, :not_a_module}
  def read(<<"FOR1", size::32, "BEAM", rest::binary>>) when size == byte_size(rest) + 4 do
    with {:ok, chunks} <- chunks(rest, %{}),
         %{"AtU8" => <<count::signed-32, table::binary>>, "ImpT" => imports} <- chunks,
         true <- Enum.all?(@also_needed, &is_map_key(chunks, &1)),
         {:ok, [name | _names] = table} <- atoms(table, -count, []),
         {:ok, native?} <- calls_load_nif(imports, table),
         {:ok, literals} <- literals(chunks["LitT"]),
         {:ok, atoms} <- atoms_in(literals ++ terms(chunks), MapSet.new(table)) do
      {:ok, %{name: name, chunks: chunks, atoms: atoms, native?: native?}}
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

  # A length of up to 15 bytes takes one byte, a longer one two.
  defp atoms(<<>>, 0, atoms), do: {:ok, Enum.reverse(atoms)}

  defp atoms(<<size::4, 0::1, _tag::3, rest::binary>>, count, atoms) when count > 0,
    do: atom(rest, size, count - 1, atoms)

  defp atoms(<<high::3, 1::2, _tag::3, low, rest::binary>>, count, atoms) when count > 0,
    do: atom(rest, high * 256 + low, count - 1, atoms)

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

  defp literals(nil), do: {:ok, []}
  defp literals(<<0::32, count::32, table::binary>>), do: literals(table, count, [])
  defp literals(_older_or_damaged), do: :error

  defp literals(<<>>, 0, literals), do: {:ok, literals}

  defp literals(<<size::32, literal::binary-size(size), rest::binary>>, count, literals)
       when count > 0,
       do: literals(rest, count - 1, [literal | literals])

  defp literals(_damaged, _count, _literals), do: :error

  defp terms(chunks), do: for(id <- @terms, term = chunks[id], term != "", do: term)

  defp atoms_in(terms, atoms) do
    Enum.reduce_while(terms, {:ok, atoms}, fn term, {:ok, atoms} ->
      with <<131, term::binary>> <- term,
           {:ok, atoms} <- walk(term, 1, atoms) do
        {:cont, {:ok, atoms}}
      else
        _damaged -> {:halt, :error}
      end
    end)
  end

  # Through a term as `:erlang.term_to_binary/1` writes it, collecting the names of its atoms. The number
  # is of the terms still to come: a list adds its elements to it and the walk goes on, so a deep term
  # needs no more memory than a flat one, and a number that isn't true runs out of bytes.
  defp walk(<<>>, 0, atoms), do: {:ok, atoms}

  defp walk(<<tag, rest::binary>>, count, atoms) when count > 0 do
    case {tag, rest} do
      {?w, <<size, name::binary-size(size), rest::binary>>} ->
        walk(rest, count - 1, MapSet.put(atoms, name))

      {?v, <<size::16, name::binary-size(size), rest::binary>>} ->
        walk(rest, count - 1, MapSet.put(atoms, name))

      {?a, <<_integer, rest::binary>>} ->
        walk(rest, count - 1, atoms)

      {?b, <<_integer::32, rest::binary>>} ->
        walk(rest, count - 1, atoms)

      {?n, <<size, _sign, _big::binary-size(size), rest::binary>>} ->
        walk(rest, count - 1, atoms)

      {?o, <<size::32, _sign, _big::binary-size(size), rest::binary>>} ->
        walk(rest, count - 1, atoms)

      {?F, <<_float::64, rest::binary>>} ->
        walk(rest, count - 1, atoms)

      {?j, rest} ->
        walk(rest, count - 1, atoms)

      {?k, <<size::16, _bytes::binary-size(size), rest::binary>>} ->
        walk(rest, count - 1, atoms)

      {?m, <<size::32, _bytes::binary-size(size), rest::binary>>} ->
        walk(rest, count - 1, atoms)

      {?M, <<size::32, _bits, _bytes::binary-size(size), rest::binary>>} ->
        walk(rest, count - 1, atoms)

      {?h, <<size, rest::binary>>} ->
        walk(rest, count - 1 + size, atoms)

      {?i, <<size::32, rest::binary>>} ->
        walk(rest, count - 1 + size, atoms)

      # A list has its tail after its elements, a map a key and a value each time, and a function of
      # another module that module, its name and its arity.
      {?l, <<size::32, rest::binary>>} ->
        walk(rest, count + size, atoms)

      {?t, <<size::32, rest::binary>>} ->
        walk(rest, count - 1 + 2 * size, atoms)

      {?q, rest} ->
        walk(rest, count + 2, atoms)

      _damaged ->
        :error
    end
  end

  defp walk(_damaged, _count, _atoms), do: :error
end
