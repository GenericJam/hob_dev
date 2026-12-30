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

      assert read.name == Atom.to_string(module)
      assert read.chunks == Map.new(chunks, fn {id, data} -> {List.to_string(id), data} end)
      assert read.atoms == length(atoms)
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

  defp made_by_hand(name) do
    size = byte_size(name)
    length = <<div(size, 256)::3, 1::2, 0::3, rem(size, 256)>>
    atoms = <<-1::signed-32, length::binary, name::binary>>
    rest = [{~c"Code", ""}, {~c"ImpT", <<0::32>>}, {~c"ExpT", ""}, {~c"StrT", ""}]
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
end
