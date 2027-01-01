defmodule HobDev.Release.NativeLibraryTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Release.NativeLibrary

  @moduletag :tmp_dir

  @hob "lib/hob_native-0.1.0"
  @variants ~w(vanilla gpui-component vanilla-inspect gpui-component-inspect)
  # Windows has no name with a double quote.
  @folder if match?({:win32, _name}, :os.type()), do: "rel {a}, 'b'", else: "rel {a}, \"b\""

  # A release whose hob_native answers `request`, as Hob.Native.NIF.Request does. The module is
  # compiled and written, never loaded here.
  defp release(dir, request, libraries) do
    release = Path.join(dir, "#{@folder} #{System.unique_integer([:positive])}")
    for sub <- ~w(ebin priv/native), do: File.mkdir_p!(Path.join([release, @hob, sub]))

    module = :"Elixir.Hob.Native.NIF.Request"

    if request do
      {:ok, ^module, beam} =
        :compile.forms([
          {:attribute, 1, :module, module},
          {:attribute, 1, :export, [request: 0]},
          {:function, 1, :request, 0, [{:clause, 1, [], [], [:erl_parse.abstract(request)]}]}
        ])

      File.write!(Path.join([release, @hob, "ebin", "#{module}.beam"]), beam)
    end

    for file <- libraries, do: File.write!(Path.join([release, @hob, "priv/native", file]), "")
    release
  end

  defp left(release) do
    assert NativeLibrary.drop_spare(release) == :ok
    release |> Path.join(@hob <> "/priv/native") |> File.ls!() |> Enum.sort()
  end

  defp built(variant, extension), do: "hob_nif_#{variant}.#{extension}"

  defp downloaded(variant, extension),
    do: "libhob_nif-v0.1.0-nif-2.15-aarch64-apple-darwin--#{variant}.#{extension}"

  # Each case starts an Erlang.
  @tag timeout: 120_000
  property "only the library the release loads is left, in both forms if it has both", %{
    tmp_dir: dir
  } do
    check all(
            loaded <- member_of(@variants),
            name <- member_of([&built/2, &downloaded/2]),
            extension <- member_of(~w(so dll)),
            others <- list_of({member_of([&built/2, &downloaded/2]), member_of(@variants)}),
            max_runs: 25
          ) do
      files = for {name, variant} <- [{name, loaded} | others], do: name.(variant, extension)

      keep =
        Enum.filter([built(loaded, extension), downloaded(loaded, extension)], &(&1 in files))

      release = release(dir, {loaded, false}, ["hob_nif.#{extension}", "NOTICES.md" | files])

      assert left(release) == Enum.sort(["NOTICES.md" | keep])
    end
  end

  test "everything stays if the release doesn't say, or names a library that isn't there", %{
    tmp_dir: dir
  } do
    files = [built("vanilla", "so"), built("vanilla-inspect", "so")]

    for request <- [nil, :none, {"gpui-component", false}, {7, false}] do
      assert left(release(dir, request, files)) == Enum.sort(files)
    end
  end

  test "a release without hob is left alone", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "lib/notes-1.0/priv/native"))
    File.write!(Path.join(dir, "lib/notes-1.0/priv/native/hob_nif_x.so"), "")

    assert NativeLibrary.drop_spare(dir) == :ok
    assert File.exists?(Path.join(dir, "lib/notes-1.0/priv/native/hob_nif_x.so"))
    assert NativeLibrary.drop_spare(Path.join(dir, "nowhere")) == :ok
  end
end
