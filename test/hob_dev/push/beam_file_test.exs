defmodule HobDev.Push.BeamFileTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Push.BeamFile
  alias HobDev.TestSupport.BeamFixture

  defp fixture(source), do: elem(BeamFixture.compile(source), 1)

  # OTP's own reader is right about a module that isn't damaged. Erlang's and Elixir's are from many
  # compilers and have every kind of chunk.
  test "agrees with OTP's reader on the modules of Elixir and stdlib" do
    paths =
      for app <- [:elixir, :stdlib, :crypto],
          path <- Path.wildcard(Path.join(:code.lib_dir(app), "ebin/*.beam")),
          do: path

    refute paths == []

    for path <- paths do
      beam = File.read!(path)
      assert {:ok, read} = BeamFile.read(beam)

      {:ok, module, chunks} = :beam_lib.all_chunks(beam)

      {:ok, {^module, [atoms: atoms, imports: imports]}} =
        :beam_lib.chunks(beam, [:atoms, :imports])

      {:ok, {^module, terms}} =
        :beam_lib.chunks(beam, [:literals, :attributes, :compile_info], [:allow_missing_chunks])

      assert read.name == Atom.to_string(module)
      assert read.chunks == Map.new(chunks, fn {id, data} -> {List.to_string(id), data} end)
      named = for {_index, atom} <- atoms, do: Atom.to_string(atom)

      meant =
        MapSet.union(
          MapSet.new(named),
          atoms_in(for {_chunk, held} <- terms, held != :missing_chunk, do: held)
        )

      assert MapSet.subset?(meant, read.atoms)

      # What is left are names of parts and options that `:beam_lib` leaves out of its answer.
      assert MapSet.size(MapSet.difference(read.atoms, meant)) < 10
      assert read.native? == {:erlang, :load_nif, 2} in imports
    end
  end

  test "knows a module that calls native code" do
    assert {:ok, %{native?: true}} = BeamFile.read(fixture(BeamFixture.native("NativeProbe", 1)))
    # Another function of the same name.
    other = """
    defmodule OtherProbe do
      @compile {:no_warn_undefined, Other}
      def f, do: {:erlang.node(), Other.load_nif(1, 2)}
    end
    """

    assert {:ok, %{native?: false}} = BeamFile.read(fixture(other))
  end

  test "reads names longer than one byte of length can say" do
    name = "Elixir." <> String.duplicate("ü", 248)
    {^name, beam} = BeamFixture.compile_empty(String.to_atom(name))
    assert String.length(name) == 255
    assert {:ok, %{name: ^name}} = BeamFile.read(beam)
  end

  # Making an atom of it would raise in the host.
  test "a module with a name longer than an atom can be is an error" do
    longest = String.duplicate("a", 255)
    assert {:ok, %{name: ^longest}} = BeamFile.read(made_by_hand(longest))
    assert BeamFile.read(made_by_hand(longest <> "a")) == {:error, :not_a_module}
  end

  # `BeamFile` reads it, and the VM never does: it has no code.
  defp made_by_hand(name, literals \\ []) do
    size = byte_size(name)
    length = <<div(size, 256)::3, 1::2, 0::3, rem(size, 256)>>
    atoms = <<-1::signed-32, length::binary, name::binary>>
    rest = [{~c"Code", ""}, {~c"ImpT", <<0::32>>}, {~c"ExpT", ""}, {~c"StrT", ""}]

    table =
      for literal <- literals, into: <<0::32, Enum.count(literals)::32>> do
        bytes = with {:bytes, bytes} <- literal, do: bytes

        bytes =
          if is_binary(bytes) and match?({:bytes, _}, literal),
            do: bytes,
            else: :erlang.term_to_binary(literal)

        <<byte_size(bytes)::32, bytes::binary>>
      end

    rest = [{~c"LitT", table} | rest]
    {:ok, beam} = :beam_lib.build_module([{~c"AtU8", atoms} | rest])
    beam
  end

  test "a module without one of the parts every module has is an error" do
    {:ok, _module, chunks} = :beam_lib.all_chunks(fixture("defmodule PartProbe do\nend"))

    for id <- [~c"AtU8", ~c"Code", ~c"ImpT", ~c"ExpT", ~c"StrT"] do
      {:ok, without} = :beam_lib.build_module(List.keydelete(chunks, id, 0))
      assert BeamFile.read(without) == {:error, :not_a_module}
    end
  end

  # `:beam_lib.all_chunks/1` raises on this one, which a property found.
  test "a module whose table of atoms ends early is an error" do
    <<start::binary-size(16), _size::32, rest::binary>> = fixture("defmodule EarlyProbe do\nend")
    assert BeamFile.read(<<start::binary, 4::32, rest::binary>>) == {:error, :not_a_module}
  end

  test "a module with two chunks of one kind is an error" do
    <<"FOR1", size::32, "BEAM", chunks::binary>> = fixture("defmodule TwiceProbe do\nend")
    twice = <<"FOR1", size + 8::32, "BEAM", chunks::binary, "AtU8", 0::32>>
    assert BeamFile.read(twice) == {:error, :not_a_module}
  end

  property "bytes that aren't a module give an error" do
    check all(bytes <- one_of([binary(), map(binary(), &("FOR1" <> &1))])) do
      assert BeamFile.read(bytes) == {:error, :not_a_module}
    end
  end

  property "a module that ends early is an error" do
    beam = fixture("defmodule CutProbe do\n  def f(x), do: Enum.map(x, & &1)\nend")

    check all(size <- integer(0..(byte_size(beam) - 1))) do
      assert BeamFile.read(binary_part(beam, 0, size)) == {:error, :not_a_module}
    end
  end

  property "a module with bytes changed gives an answer or an error, and makes no atom" do
    beam = fixture("defmodule DamagedProbe do\n  def f(x), do: Enum.map(x, & &1)\nend")

    check all(
            at <- integer(0..(byte_size(beam) - 1)),
            bytes <- binary(min_length: 1, max_length: 4),
            max_runs: 1000
          ) do
      <<start::binary-size(^at), rest::binary>> = beam

      case BeamFile.read(start <> bytes <> binary_slice(rest, byte_size(bytes)..-1//1)) do
        {:ok, %{name: name}} -> assert name == "Elixir.DamagedProbe" or not atom?(name)
        error -> assert error == {:error, :not_a_module}
      end
    end
  end

  defp atom?(name) do
    is_atom(String.to_existing_atom(name))
  rescue
    ArgumentError -> false
  end

  property "finds the atoms in any term, and nothing else" do
    check all(term <- term_with_atoms()) do
      assert {:ok, %{atoms: atoms}} = BeamFile.read(made_by_hand("probe", [term]))
      assert MapSet.equal?(atoms, MapSet.put(atoms_in(term), "probe"))
    end
  end

  property "a term that ends early, or has a number that isn't true, is an error" do
    check all(
            term <- term_with_atoms(),
            <<131, bytes::binary>> = :erlang.term_to_binary(term),
            size <- integer(0..(byte_size(bytes) - 1))
          ) do
      beam = made_by_hand("probe", [{:bytes, <<131, binary_part(bytes, 0, size)::binary>>}])
      assert BeamFile.read(beam) == {:error, :not_a_module}
    end

    for bytes <- [<<131, ?l, 0xFFFFFFFF::32, ?a, 1>>, <<131, ?t, 0xFFFFFFFF::32>>, <<131, 0>>, ""] do
      assert BeamFile.read(made_by_hand("probe", [{:bytes, bytes}])) == {:error, :not_a_module}
    end
  end

  defp term_with_atoms do
    leaf =
      one_of([
        atom(:alphanumeric),
        constant(String.to_atom(String.duplicate("ü", 200))),
        integer(),
        constant(2 ** 80),
        constant(-(2 ** 3000)),
        float(),
        binary(),
        bitstring(),
        constant([1, 2, 3]),
        constant(List.to_tuple(Enum.to_list(1..299) ++ [:last_of_many])),
        constant(&Enum.map/2)
      ])

    tree(leaf, fn inner ->
      one_of([
        list_of(inner, max_length: 4),
        map({inner, inner}, fn {head, tail} -> [head | tail] end),
        map(list_of(inner, max_length: 4), &List.to_tuple/1),
        map(list_of({inner, inner}, max_length: 3), &Map.new/1)
      ])
    end)
  end

  defp atoms_in(term) when is_atom(term), do: MapSet.new([Atom.to_string(term)])
  defp atoms_in([head | tail]), do: MapSet.union(atoms_in(head), atoms_in(tail))
  defp atoms_in(term) when is_tuple(term), do: term |> Tuple.to_list() |> atoms_in()
  defp atoms_in(term) when is_map(term), do: term |> Map.to_list() |> atoms_in()

  defp atoms_in(term) when is_function(term) do
    {:module, module} = Function.info(term, :module)
    {:name, name} = Function.info(term, :name)
    MapSet.new([Atom.to_string(module), Atom.to_string(name)])
  end

  defp atoms_in(_other), do: MapSet.new()
end
