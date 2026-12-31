defmodule HobDev.Release.NativeLibrary do
  @moduledoc """
  Which of hob's native libraries a release loads.

  `deps/hob_native/priv/native` collects a library for each way an app was built: the one of
  `mix run`, with the inspector's window capture, and the one of a production build. `mix release`
  copies the folder, and each library has 20 to 36 MB. The names don't say which one the release
  loads, but `hob_native` compiled in does.
  """

  @module "Elixir.Hob.Native.NIF.Request"

  @doc """
  Removes the libraries from `release` that it doesn't load.

  Nothing is removed if the release has no `hob_native`, or one that doesn't say, or if the library
  it names isn't there. If the same library is there twice, built here and downloaded, both stay.
  """
  @spec drop_spare(Path.t()) :: :ok
  def drop_spare(release) do
    lib = Path.join(release, "lib")

    for name <- list(lib), name =~ ~r/\Ahob_native-/ do
      native = Path.join([lib, name, "priv/native"])
      libraries = native |> list() |> Enum.filter(&(&1 =~ ~r/\A(lib)?hob_nif.*\.(so|dll)\z/))

      with {:ok, variant} <- variant(Path.join([lib, name, "ebin"])),
           {[_ | _], spare} <- Enum.split_with(libraries, &variant?(&1, variant)) do
        Enum.each(spare, &File.rm!(Path.join(native, &1)))
      end
    end

    :ok
  end

  # `hob_nif_<variant>` when it was built here, `libhob_nif-v<version>-...--<variant>` when it was
  # downloaded.
  defp variant?(file, variant) do
    name = Path.rootname(file)
    name == "hob_nif_" <> variant or String.ends_with?(name, "--" <> variant)
  end

  # In a VM of its own, for this one may have loaded a hob_native itself. The module holds only the
  # answer: asking it loads no native library.
  defp variant(ebin) do
    ask = """
    case '#{@module}':request() of
      {Variant, _} -> io:put_chars(["variant=", Variant]);
      _ -> ok
    end,
    halt().
    """

    with true <- File.regular?(Path.join(ebin, @module <> ".beam")),
         erl when is_binary(erl) <- System.find_executable("erl"),
         {output, 0} <-
           System.cmd(erl, ["-noshell", "-noinput", "-pa", ebin, "-eval", ask],
             env: [
               {"ERL_AFLAGS", nil},
               {"ERL_FLAGS", nil},
               {"ERL_ZFLAGS", nil},
               {"ERL_CRASH_DUMP_BYTES", "0"}
             ],
             stderr_to_stdout: true
           ),
         [_, variant] <- Regex.run(~r/variant=([\w-]+)\z/, output) do
      {:ok, variant}
    else
      _no_answer -> :error
    end
  end

  defp list(folder) do
    case File.ls(folder) do
      {:ok, names} -> names
      {:error, _reason} -> []
    end
  end
end
