defmodule HobDev.Push.Manifest do
  @moduledoc """
  The modules an app consists of, each with a hash of what it does.

  ## The content hash

  Two builds of a module get the same hash when they do the same. It covers every chunk of the `.beam`
  file except five. Four are never read by the VM's loader:

  - `Dbgi`, the source as a syntax tree, for debuggers and `:cover`;
  - `Docs`, the documentation;
  - `ExCk`, notes for Elixir's compiler;
  - `LocT`, the names of private functions, for tools that take code apart.

  The fifth is `CInf`: with what compiler and options the module was built, and from which file, as a
  whole path. That is another one in each checkout, so with it two machines would never have the same
  module. Only `module_info(:compile)` shows it, and nothing the module does depends on it.

  Everything else counts, also what looks like noise. `Line` has the line numbers in stack traces, and the
  file's path within the project. `Attr` has the attributes in `module_info(:attributes)`, which
  `:beam_lib.md5/1` leaves out. A chunk this list doesn't know counts too. So does a path that the code
  itself holds, as with `__DIR__`: such a module isn't the same in two checkouts.
  """

  alias HobDev.Push.BeamFile

  @unread_chunks ["Dbgi", "Docs", "ExCk", "LocT"]
  @left_out ["CInf" | @unread_chunks]
  @domain "hob-beam-v2\0"

  @typedoc "The content hash of each module, by name: `\"Elixir.MyApp.Window\"`."
  @type t :: %{String.t() => <<_::256>>}

  @typedoc "`md5` is what `module_info(:md5)` returns once the module is loaded."
  @type entry :: %{hash: <<_::256>>, md5: <<_::128>>, beam: binary()}

  @type modules :: %{String.t() => entry()}

  @doc "The chunks that the VM never reads."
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
      for {id, data} <- Enum.sort(chunks), id not in @left_out do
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
  Which apps `app` needs at run time, itself included, of those in a Mix build directory such as
  `_build/dev`.

  It follows the `.app` files. An app that isn't in the build is one of Erlang's or Elixir's. So a
  dependency with `runtime: false`, as hob_dev is, isn't among them. `wanted` has, by app, what these files may
  not have yet.
  """
  @spec needed(Path.t(), atom(), %{atom() => [atom()]}) ::
          {:ok, [atom()]} | {:error, {Path.t(), term()}}
  def needed(build_path, app, wanted \\ %{}) do
    ebin = &ebin(build_path, &1)

    # Without this, a misspelled name would be an app without modules.
    if File.dir?(ebin.(app)) do
      with {:ok, apps} <- needed([app], MapSet.new(), ebin, wanted), do: {:ok, Enum.sort(apps)}
    else
      {:error, {ebin.(app), :enoent}}
    end
  end

  @doc "Where the compiled modules of an app are in a Mix build directory."
  @spec ebin(Path.t(), atom()) :: Path.t()
  def ebin(build_path, app), do: Path.join([build_path, "lib", Atom.to_string(app), "ebin"])

  defp needed([], seen, _ebin, _wanted), do: {:ok, seen}

  defp needed([app | rest], seen, ebin, wanted) do
    if app in seen or not File.dir?(ebin.(app)) do
      needed(rest, seen, ebin, wanted)
    else
      path = Path.join(ebin.(app), "#{app}.app")

      case :file.consult(path) do
        {:ok, [{:application, ^app, properties}]} ->
          # `applications` has the optional ones as well.
          next =
            Keyword.get(properties, :applications, []) ++
              Keyword.get(properties, :included_applications, []) ++ Map.get(wanted, app, [])

          needed(next ++ rest, MapSet.put(seen, app), ebin, wanted)

        {:ok, _other} ->
          {:error, {path, :not_an_app_file}}

        {:error, reason} ->
          {:error, {path, reason}}
      end
    end
  end
end
