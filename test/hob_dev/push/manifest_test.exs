defmodule HobDev.Push.ManifestTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Push.Manifest
  alias HobDev.TestSupport.BeamFixture

  setup do
    dir = BeamFixture.temp_dir!("hob-manifest")
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  defp compile_binary(source, file) do
    [{mod, bin}] = Code.compile_string(source, file)
    :code.purge(mod)
    :code.delete(mod)
    bin
  end

  test "content_hash ignores Docs and CInf changes", %{dir: dir} do
    src_a = """
    defmodule HobDev.ManifestProbe.Doc do
      @moduledoc "first doc"
      def add(a, b), do: a + b
    end
    """

    src_b = """
    defmodule HobDev.ManifestProbe.Doc do
      @moduledoc "second doc"
      def add(a, b), do: a + b
    end
    """

    bin_a = compile_binary(src_a, Path.join(dir, "doc.ex"))
    bin_b = compile_binary(src_b, Path.join(dir, "doc.ex"))

    assert Manifest.content_hash(bin_a) == Manifest.content_hash(bin_b)
  end

  test "content_hash changes when executable code changes", %{dir: dir} do
    bin_a =
      compile_binary(
        "defmodule HobDev.ManifestProbe.Code do\n  def f(x), do: x + 1\nend",
        Path.join(dir, "code.ex")
      )

    bin_b =
      compile_binary(
        "defmodule HobDev.ManifestProbe.Code do\n  def f(x), do: x + 2\nend",
        Path.join(dir, "code.ex")
      )

    refute Manifest.content_hash(bin_a) == Manifest.content_hash(bin_b)
  end

  test "content_hash changes when persisted module attributes change", %{dir: dir} do
    src = fn value ->
      """
      defmodule HobDev.ManifestProbe.Attr do
        Module.register_attribute(__MODULE__, :tag, persist: true)
        @tag #{inspect(value)}
        def f(x), do: x
      end
      """
    end

    bin_a = compile_binary(src.(:one), Path.join(dir, "attr.ex"))
    bin_b = compile_binary(src.(:two), Path.join(dir, "attr.ex"))

    assert :beam_lib.md5(bin_a) == :beam_lib.md5(bin_b)
    refute Manifest.content_hash(bin_a) == Manifest.content_hash(bin_b)
  end

  test "content_hash changes when line numbers shift", %{dir: dir} do
    bin_a =
      compile_binary(
        "defmodule HobDev.ManifestProbe.Line do\n  def f(x), do: x\nend",
        Path.join(dir, "line.ex")
      )

    bin_b =
      compile_binary(
        "defmodule HobDev.ManifestProbe.Line do\n\n\n  def f(x), do: x\nend",
        Path.join(dir, "line.ex")
      )

    refute Manifest.content_hash(bin_a) == Manifest.content_hash(bin_b)
  end

  test "inspect_beam detects erlang:load_nif/2 imports", %{dir: dir} do
    nif_bin = compile_binary(BeamFixture.nif_source(:v1), Path.join(dir, "nif.ex"))
    plain_bin = compile_binary(BeamFixture.helper_source(1), Path.join(dir, "helper.ex"))

    assert {:ok, {"Elixir.HobDev.PushFixture.FakeNif", %{loads_nif: true}}} =
             Manifest.inspect_beam(nif_bin, "demo")

    assert {:ok, {"Elixir.HobDev.PushFixture.Helper", %{loads_nif: false}}} =
             Manifest.inspect_beam(plain_bin, "demo")
  end

  test "content_hash returns error on invalid bytes" do
    assert {:error, {:invalid_beam, _reason}} = Manifest.content_hash("not a beam")
  end

  test "from_build follows runtime closure and skips excluded deps", %{dir: dir} do
    for {app, deps, src} <- [
          {"my_app", [:rt_dep, :dev_dep], "defmodule MyBuild.Root do\n  def a, do: 1\nend"},
          {"rt_dep", [:trans_dep], "defmodule MyBuild.Rt do\n  def b, do: 2\nend"},
          {"trans_dep", [], "defmodule MyBuild.Trans do\n  def c, do: 3\nend"},
          {"dev_dep", [:dev_only_trans], "defmodule MyBuild.Dev do\n  def d, do: 4\nend"},
          {"dev_only_trans", [], "defmodule MyBuild.DevTrans do\n  def e, do: 5\nend"}
        ] do
      ebin = Path.join([dir, "lib", app, "ebin"])
      File.mkdir_p!(ebin)
      app_term = "{application, #{app}, [{vsn, \"0.1.0\"}, {applications, #{inspect(deps)}}]}.\n"
      File.write!(Path.join(ebin, "#{app}.app"), app_term)
      BeamFixture.compile_to_dir!(ebin, [{"#{app}.ex", src}])
    end

    assert {:ok, manifest, paths} = Manifest.from_build(dir, :my_app, exclude: [:dev_dep])
    names = Map.keys(manifest.modules) |> Enum.sort()

    assert names == ["Elixir.MyBuild.Root", "Elixir.MyBuild.Rt", "Elixir.MyBuild.Trans"]
    assert Map.keys(paths) |> Enum.sort() == names
  end

  property "noise chunks added or replaced leave content_hash unchanged" do
    base =
      compile_binary(
        "defmodule HobDev.ManifestProbe.Prop do\n  def f(x), do: x + 1\nend",
        "/tmp/hob-prop/prop.ex"
      )

    {:ok, _mod, chunks} = :beam_lib.all_chunks(base)
    {:ok, expected} = Manifest.content_hash(base)

    check all noise_id <- StreamData.member_of(Enum.map(Manifest.noise_chunks(), &String.to_charlist/1)),
              noise_bytes <- StreamData.binary(max_length: 128) do
      updated = List.keystore(chunks, noise_id, 0, {noise_id, noise_bytes})
      {:ok, rebuilt} = :beam_lib.build_module(updated)
      assert {:ok, ^expected} = Manifest.content_hash(rebuilt)
    end
  end

  property "any non-beam binary yields an error instead of crashing" do
    check all bytes <- StreamData.binary(max_length: 256) do
      result = Manifest.content_hash(bytes)
      assert match?({:error, {:invalid_beam, _}}, result) or match?({:ok, _}, result)
    end
  end
end
