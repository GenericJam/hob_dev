defmodule HobDev.Push.ManifestTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Push.{BeamFile, Manifest}
  alias HobDev.TestSupport.{BeamFixture, Files, PushGenerators}

  defp hash(beam) do
    {:ok, %{chunks: chunks}} = BeamFile.read(beam)
    Manifest.content_hash(chunks)
  end

  defp compile(body, file \\ "module.ex", name \\ BeamFixture.unique_name("Manifest")) do
    {_name, beam} = BeamFixture.compile("defmodule #{name} do\n#{body}\nend", file)
    beam
  end

  describe "the content hash" do
    setup do
      %{name: BeamFixture.unique_name("Hash")}
    end

    test "is the same when only the documentation changed", %{name: name} do
      first = compile(~s(@doc "first"\ndef f, do: 1), "a.ex", name)
      second = compile(~s(@doc "other"\ndef f, do: 1), "a.ex", name)

      assert first != second
      assert hash(first) == hash(second)
    end

    # What differs between two checkouts, as `mix compile` in both shows: see `Mix.Tasks.Hob.PushTest`.
    test "is the same for the same file in another folder", %{name: name} do
      {:ok, _module, chunks} = :beam_lib.all_chunks(compile("def f, do: 1", "a.ex", name))

      [first, second] =
        for source <- [~c"/home/a/lib/a.ex", ~c"c:/b/lib/a.ex"] do
          compiled = :erlang.term_to_binary(version: ~c"10", options: [], source: source)

          {:ok, beam} =
            :beam_lib.build_module(List.keyreplace(chunks, ~c"CInf", 0, {~c"CInf", compiled}))

          beam
        end

      assert first != second
      assert hash(first) == hash(second)
    end

    # It would name a file of the other machine.
    test "is another one if the code itself has the folder", %{name: name} do
      [first, second] =
        for dir <- ["/home/a", "/mnt/b"], do: compile("def f, do: __DIR__", "#{dir}/a.ex", name)

      refute hash(first) == hash(second)
    end

    test "changes with code, attributes and line numbers", %{name: name} do
      attribute =
        &"Module.register_attribute(__MODULE__, :tag, persist: true)\n@tag #{&1}\ndef f, do: 1"

      for {first, second} <- [
            {compile("def f, do: 1", "a.ex", name), compile("def f, do: 2", "a.ex", name)},
            {compile(attribute.(1), "a.ex", name), compile(attribute.(2), "a.ex", name)},
            {compile("def f, do: g()\ndef g, do: raise(\"x\")", "a.ex", name),
             compile("def f, do: g()\n\ndef g, do: raise(\"x\")", "a.ex", name)}
          ] do
        refute hash(first) == hash(second)
      end
    end

    # The claim the hash rests on. The VM is asked, not the documentation. Modules without these parts are
    # what releases are made of. One with anything else changed must never be loaded in a test: the VM
    # doesn't check, and has taken all of a machine's memory.
    test "leaves out, but for CInf, only chunks the VM does without" do
      name = BeamFixture.unique_name("Unread")
      source = "defmodule #{name} do\ndef f(x), do: g(x) + 1\ndefp g(x), do: x * 2\nend"
      {^name, beam} = BeamFixture.compile(source)
      {:ok, module, chunks} = :beam_lib.all_chunks(beam)
      {:module, ^module} = :code.load_binary(module, ~c"fixture", beam)
      seen = {module.module_info(), module.f(20)}

      for id <- Manifest.unread_chunks() do
        id = String.to_charlist(id)
        assert List.keymember?(chunks, id, 0)
        {:ok, without} = :beam_lib.build_module(List.keydelete(chunks, id, 0))
        assert hash(without) == hash(beam)

        :code.purge(module)
        assert {:module, ^module} = :code.load_binary(module, ~c"fixture", without)
        assert {module.module_info(), module.f(20)} == seen
      end

      :code.purge(module)
      :code.delete(module)
    end

    property "changes with a change in any other chunk" do
      {:ok, %{chunks: chunks}} = BeamFile.read(compile("def f(x), do: x + 1"))
      read = Map.keys(Map.drop(chunks, ["CInf" | Manifest.unread_chunks()]))

      check all(id <- member_of(read), more <- binary(min_length: 1)) do
        changed = Map.update!(chunks, id, &(&1 <> more))
        refute Manifest.content_hash(changed) == Manifest.content_hash(chunks)
      end
    end

    # Without the lengths, bytes could move from the end of one chunk into the next.
    property "is another one for other chunks" do
      chunks =
        optional_map(Map.new(["Attr", "Code", "Line", "LitT"], &{&1, binary(max_length: 6)}))

      check all(one <- chunks, other <- chunks, one != other) do
        refute Manifest.content_hash(one) == Manifest.content_hash(other)
      end
    end
  end

  property "two manifests have the same digest only if they are the same" do
    check all(one <- PushGenerators.manifest(), other <- PushGenerators.manifest()) do
      assert Manifest.digest(one) == Manifest.digest(other) == (one == other)
    end
  end

  describe "the apps an app needs" do
    setup do
      %{dir: Files.temp_dir()}
    end

    defp build(dir, app, needs, properties \\ []) do
      ebin = Path.join([dir, "lib", Atom.to_string(app), "ebin"])
      File.mkdir_p!(ebin)
      {name, beam} = BeamFixture.compile(BeamFixture.value(BeamFixture.unique_name("Build"), app))
      File.write!(Path.join(ebin, name <> ".beam"), beam)
      write_app(dir, app, [{:applications, needs} | properties])
      name
    end

    defp write_app(dir, app, properties) do
      text = :io_lib.format(~c"~p.~n", [{:application, app, properties}])
      File.write!(Path.join([dir, "lib", Atom.to_string(app), "ebin", "#{app}.app"]), text)
    end

    test "are those its .app files name, as far as they are in the build", %{dir: dir} do
      build(dir, :my_app, [:kernel, :stdlib, :needed])
      build(dir, :needed, [:deeper, :my_app])
      build(dir, :deeper, [], included_applications: [:included])
      build(dir, :included, [])
      build(dir, :unrelated, [])

      needed = [:deeper, :included, :my_app, :needed]
      assert Manifest.needed(dir, :my_app) == {:ok, needed}

      # What only the caller knows of, if it is in the build and something leads to the app that wants it.
      assert Manifest.needed(dir, :my_app, %{elsewhere: [:unrelated]}) == {:ok, needed}
      wanted = %{deeper: [:unrelated, :not_built]}
      assert Manifest.needed(dir, :my_app, wanted) == {:ok, needed ++ [:unrelated]}
    end

    test "are an error for an app that isn't there", %{dir: dir} do
      build(dir, :my_app, [])
      assert {:error, {path, :enoent}} = Manifest.needed(dir, :my_ap)
      assert path =~ "my_ap/ebin"
    end

    test "are an error if an .app file can't be read", %{dir: dir} do
      build(dir, :my_app, [])
      path = Path.join([dir, "lib", "my_app", "ebin", "my_app.app"])

      File.write!(path, "{application, my_app, [{applications, [:kernel]}]}.")
      assert {:error, {^path, _reason}} = Manifest.needed(dir, :my_app)

      File.write!(path, "{application, other, []}.")
      assert Manifest.needed(dir, :my_app) == {:error, {path, :not_an_app_file}}

      File.rm!(path)
      assert Manifest.needed(dir, :my_app) == {:error, {path, :enoent}}
    end

    test "with a damaged module can't be read, and the error names the file", %{dir: dir} do
      name = build(dir, :my_app, [])
      ebin = Path.join([dir, "lib", "my_app", "ebin"])
      assert {:ok, %{^name => _entry}} = Manifest.from_dirs([ebin])

      path = Path.join(ebin, name <> ".beam")
      File.write!(path, "half")
      assert Manifest.from_dirs([ebin]) == {:error, {path, :not_a_module}}
    end
  end
end
