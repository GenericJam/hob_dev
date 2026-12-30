defmodule HobDev.Push.Manifest do
  @moduledoc """
  The modules an app consists of, each with a hash of what it does.

  ## The content hash

  Two builds of a module get the same hash when the VM can't tell them apart. It covers every chunk
  of the `.beam` file except four, which the VM's loader never reads:

  - `Dbgi`, the source as a syntax tree, for debuggers and `:cover`;
  - `Docs`, the documentation;
  - `ExCk`, notes for Elixir's compiler;
  - `LocT`, the names of private functions, for tools that take code apart.

  So a changed `@doc` alone isn't a reason to load a module again. A program could only notice by
  opening the module's `.beam` file, and a pushed module has no file on the target.

  Everything else counts, also what looks like noise. `CInf` has the compiler options and the path
  of the source, which `module_info(:compile)` returns. `Line` has the line numbers in stack traces.
  `Attr` has the attributes in `module_info(:attributes)`, which `:beam_lib.md5/1` leaves out. A
  chunk this list doesn't know counts too.
  """

  alias HobDev.Push.BeamFile

  @unread_chunks ["Dbgi", "Docs", "ExCk", "LocT"]
  @domain "hob-beam-v1\0"

  @typedoc "The content hash of each module, by name: `\"Elixir.MyApp.Window\"`."
  @type t :: %{String.t() => <<_::256>>}

  @typedoc "`md5` is what `module_info(:md5)` returns once the module is loaded."
  @type entry :: %{hash: <<_::256>>, md5: <<_::128>>, beam: binary()}

  @type modules :: %{String.t() => entry()}

  @doc "The chunks the content hash leaves out."
  @spec unread_chunks() :: [String.t()]
  def unread_chunks, do: @unread_chunks

  @doc "The content hashes alone."
  @spec hashes(modules()) :: t()
  def hashes(modules), do: Map.new(modules, fn {name, entry} -> {name, entry.hash} end)

  @doc "One hash for a whole manifest, by which two machines know that they mean the same."
  @spec digest(t()) :: <<_::256>>
  def digest(manifest) do
    entries = for {name, hash} <- Enum.sort(manifest), do: [<<byte_size(name)::16>>, name, hash]
    :crypto.hash(:sha256, entries)
  end

  @doc "The content hash of a module, from the chunks `HobDev.Push.BeamFile.read/1` returns."
  @spec content_hash(%{String.t() => binary()}) :: <<_::256>>
  def content_hash(chunks) do
    parts =
      for {id, data} <- Enum.sort(chunks), id not in @unread_chunks do
        [id, <<byte_size(data)::64>>, data]
      end

    :crypto.hash(:sha256, [@domain | parts])
  end

  @doc "Reads every module in the given `ebin` directories."
  @spec from_dirs([Path.t()]) :: {:ok, modules()} | {:error, {Path.t(), term()}}
  def from_dirs(dirs) do
    with {:ok, paths} <- collect(dirs, &beam_paths/1),
         {:ok, modules} <- collect(paths, &read_module/1),
         do: {:ok, Map.new(modules)}
  end

  defp beam_paths(dir) do
    with {:ok, files} <- File.ls(dir),
         do: {:ok, for(file <- files, Path.extname(file) == ".beam", do: Path.join(dir, file))}
  end

  defp read_module(path) do
    with {:ok, beam} <- File.read(path),
         {:ok, %{name: name, chunks: chunks}} <- BeamFile.read(beam),
         {:ok, {_module, md5}} <- :beam_lib.md5(beam),
         do: {:ok, [{name, %{hash: content_hash(chunks), md5: md5, beam: beam}}]}
  end

  # The lists `read` returns for each path, joined, or the first error with its path.
  defp collect(paths, read) do
    result =
      Enum.reduce_while(paths, [], fn path, lists ->
        case read.(path) do
          {:ok, list} -> {:cont, [list | lists]}
          {:error, reason} -> {:halt, {:error, {path, reason}}}
        end
      end)

    if is_list(result), do: {:ok, Enum.concat(result)}, else: result
  end

  @doc """
  Reads the modules of `app` and of every app it needs at run time, from a Mix build directory such
  as `_build/dev`.

  It follows the `.app` files. An app that isn't in the build is taken for one of Erlang's or
  Elixir's, which the target has. In a development build the `.app` file also names dependencies
  marked `only: :dev`; name those in `exclude`, and what only they need is left out too.
  """
  @spec from_build(Path.t(), atom(), [atom()]) :: {:ok, modules()} | {:error, {Path.t(), term()}}
  def from_build(build_path, app, exclude \\ []) do
    ebin = fn name -> Path.join([build_path, "lib", Atom.to_string(name), "ebin"]) end

    # Without this, a misspelled name would be an app without modules, and pushing it would delete
    # every module on the target.
    if File.dir?(ebin.(app)) do
      with {:ok, apps} <- needed([app], MapSet.new(), ebin, exclude),
           do: apps |> Enum.map(ebin) |> from_dirs()
    else
      {:error, {ebin.(app), :enoent}}
    end
  end

  defp needed([], seen, _ebin, _exclude), do: {:ok, seen}

  defp needed([app | rest], seen, ebin, exclude) do
    if app in seen or app in exclude or not File.dir?(ebin.(app)) do
      needed(rest, seen, ebin, exclude)
    else
      path = Path.join(ebin.(app), "#{app}.app")

      case :file.consult(path) do
        {:ok, [{:application, ^app, properties}]} ->
          # `applications` has the optional ones as well.
          next =
            Keyword.get(properties, :applications, []) ++
              Keyword.get(properties, :included_applications, [])

          needed(next ++ rest, MapSet.put(seen, app), ebin, exclude)

        {:ok, _other} ->
          {:error, {path, :not_an_app_file}}

        {:error, reason} ->
          {:error, {path, reason}}
      end
    end
  end
end
