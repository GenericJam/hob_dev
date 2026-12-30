defmodule HobDev.Push.Manifest do
  @moduledoc """
  Describes which compiled BEAM modules an application consists of, keyed by
  module name string (never creating atoms from untrusted input).

  ## Content hashing and debug-info noise

  Each entry keeps three hashes:

  - `hash`: SHA-256 over the sorted BEAM chunks excluding `CInf`, `DbgB`, `Dbgi`,
    `Docs`, `ExCk` and `LocT`, length-prefixed with a domain tag. Those chunks
    hold compiler options, source paths, debug ASTs, BEAM debug info, docs,
    compiler checker caches and local function tables; ignoring them avoids
    re-pushing when only docs, comments inside debug info, or compile metadata
    change. **Caveat:** an app that calls `Code.fetch_docs/1`,
    `module_info(:compile)` or `:beam_lib.chunks/2` on `:debug_info` at runtime
    can observe changes in those dropped chunks.
  - `raw_hash`: SHA-256 of the exact `.beam` bytes sent on the wire. The host
    verifies `raw_hash` before parsing or loading any received bytes, so
    truncation or tampering of any chunk is always refused.
  - `md5`: `:beam_lib.md5/1`, matching `module_info(:md5)` on the running VM for
    post-load attestation (the same check `MobDev.Attest` performs).

  Two chunks are intentionally **kept** in `hash` even though some tools strip
  them:

  - `Attr` holds persisted module attributes (`Module.register_attribute/3` with
    `persist: true`), behaviours and `vsn`, which are visible at runtime via
    `module_info(:attributes)`. `:beam_lib.md5/1` ignores `Attr` and misses
    persisted-attribute changes.
  - `Line` holds filenames and line numbers reported in runtime stacktraces.
    Ignoring it avoids re-pushing on blank-line edits or directory moves, at the
    cost of stale stacktrace line numbers; keeping it preserves accurate
    stacktraces during development.

  Unknown future OTP chunks are kept by default because we exclude a fixed list
  of known non-execution chunks rather than allow-listing today's chunks.
  """

  @noise_chunks [~c"CInf", ~c"DbgB", ~c"Dbgi", ~c"Docs", ~c"ExCk", ~c"LocT"]
  @hash_domain "hob-beam-content-v1\0"

  @type entry :: %{
          hash: String.t(),
          raw_hash: String.t(),
          md5: String.t(),
          size: non_neg_integer(),
          app: String.t(),
          loads_nif: boolean()
        }

  @type t :: %__MODULE__{
          modules: %{String.t() => entry()}
        }

  defstruct modules: %{}

  @doc "Returns an empty manifest."
  @spec new(%{String.t() => entry()}) :: t()
  def new(modules \\ %{}), do: %__MODULE__{modules: modules}

  @doc "Chunk IDs excluded from `content_hash/1`."
  @spec noise_chunks() :: [String.t()]
  def noise_chunks, do: Enum.map(@noise_chunks, &List.to_string/1)

  @doc """
  Computes the noise-ignoring content SHA-256 (lowercase hex) of a `.beam` binary.
  """
  @spec content_hash(binary()) :: {:ok, String.t()} | {:error, term()}
  def content_hash(binary) when is_binary(binary) do
    case :beam_lib.all_chunks(binary) do
      {:ok, _module, chunks} ->
        digest =
          chunks
          |> Enum.reject(fn {id, _data} -> id in @noise_chunks end)
          |> Enum.sort_by(fn {id, _data} -> id end)
          |> hash_chunks()

        {:ok, digest}

      {:error, :beam_lib, reason} ->
        {:error, {:invalid_beam, reason}}
    end
  end

  @doc """
  Parses a `.beam` binary and returns `{:ok, {module_name, entry}}` or `{:error, reason}`.
  """
  @spec inspect_beam(binary(), String.t()) :: {:ok, {String.t(), entry()}} | {:error, term()}
  def inspect_beam(binary, app) when is_binary(binary) and is_binary(app) do
    with {:ok, module, chunks} <- all_chunks(binary),
         {:ok, {^module, md5}} <- beam_md5(binary) do
      hash =
        chunks
        |> Enum.reject(fn {id, _data} -> id in @noise_chunks end)
        |> Enum.sort_by(fn {id, _data} -> id end)
        |> hash_chunks()

      raw_hash = :crypto.hash(:sha256, binary) |> Base.encode16(case: :lower)

      entry = %{
        hash: hash,
        raw_hash: raw_hash,
        md5: Base.encode16(md5, case: :lower),
        size: byte_size(binary),
        app: app,
        loads_nif: loads_nif?(binary)
      }

      {:ok, {Atom.to_string(module), entry}}
    end
  end

  @doc """
  Reports whether a `.beam` binary imports `:erlang.load_nif/2`.
  """
  @spec loads_nif?(binary()) :: boolean()
  def loads_nif?(binary) when is_binary(binary) do
    case :beam_lib.chunks(binary, [:imports]) do
      {:ok, {_module, [imports: imports]}} -> {:erlang, :load_nif, 2} in imports
      {:error, :beam_lib, _reason} -> false
    end
  end

  @doc """
  Builds a manifest from explicit `{app, beam_path}` pairs.
  """
  @spec from_beams([{String.t(), Path.t()}]) :: {:ok, t()} | {:error, term()}
  def from_beams(items) when is_list(items) do
    Enum.reduce_while(items, {:ok, %{}}, fn {app, path}, {:ok, acc} ->
      with {:ok, binary} <- File.read(path),
           {:ok, {name, entry}} <- inspect_beam(binary, app) do
        {:cont, {:ok, Map.put(acc, name, entry)}}
      else
        {:error, reason} -> {:halt, {:error, {path, reason}}}
      end
    end)
    |> case do
      {:ok, modules} -> {:ok, %__MODULE__{modules: modules}}
      error -> error
    end
  end

  @doc """
  Builds a manifest and `{module_name => path}` lookup from `{app, ebin_dir}` pairs.
  """
  @spec from_dirs([{String.t(), Path.t()}]) ::
          {:ok, t(), %{String.t() => Path.t()}} | {:error, term()}
  def from_dirs(app_dirs) when is_list(app_dirs) do
    Enum.reduce_while(app_dirs, {:ok, %{}, %{}}, fn {app, dir}, {:ok, modules, paths} ->
      case beam_files(dir) do
        {:ok, files} ->
          load_dir_beams(app, files, modules, paths)

        {:error, reason} ->
          {:halt, {:error, {dir, reason}}}
      end
    end)
    |> case do
      {:ok, modules, paths} -> {:ok, %__MODULE__{modules: modules}, paths}
      error -> error
    end
  end

  @doc """
  Builds a manifest for `app` and its runtime dependency closure under `build_path`.

  Follows `applications`, `included_applications` and compiled `optional_applications`
  in each `<build_path>/lib/<dep>/ebin/<dep>.app`. Apps in `opts[:exclude]`
  (such as dev-only or `runtime: false` deps) are skipped along with dependencies
  reachable only through them.
  """
  @spec from_build(Path.t(), String.t() | atom(), keyword()) ::
          {:ok, t(), %{String.t() => Path.t()}} | {:error, term()}
  def from_build(build_path, app, opts \\ []) do
    root_app = to_string(app)
    exclude = opts |> Keyword.get(:exclude, []) |> MapSet.new(&to_string/1)
    lib_dir = Path.join(build_path, "lib")
    apps = runtime_closure(MapSet.new([root_app]), [root_app], lib_dir, exclude)

    app_dirs =
      apps
      |> Enum.sort()
      |> Enum.flat_map(fn name ->
        ebin = Path.join([lib_dir, name, "ebin"])
        if File.dir?(ebin), do: [{name, ebin}], else: []
      end)

    from_dirs(app_dirs)
  end

  defp load_dir_beams(app, files, modules, paths) do
    Enum.reduce_while(files, {:ok, modules, paths}, fn path, {:ok, mods, path_acc} ->
      with {:ok, binary} <- File.read(path),
           {:ok, {name, entry}} <- inspect_beam(binary, app) do
        {:cont, {:ok, Map.put(mods, name, entry), Map.put(path_acc, name, path)}}
      else
        {:error, reason} -> {:halt, {:error, {path, reason}}}
      end
    end)
    |> case do
      {:ok, mods, path_acc} -> {:cont, {:ok, mods, path_acc}}
      {:error, _reason} = error -> {:halt, error}
    end
  end

  defp beam_files(dir) do
    case File.ls(dir) do
      {:ok, entries} ->
        files =
          entries
          |> Enum.filter(&String.ends_with?(&1, ".beam"))
          |> Enum.sort()
          |> Enum.map(&Path.join(dir, &1))

        {:ok, files}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp runtime_closure(seen, [], _lib_dir, _exclude), do: seen

  defp runtime_closure(seen, frontier, lib_dir, exclude) do
    discovered =
      frontier
      |> Enum.flat_map(fn app -> app_deps(lib_dir, app) end)
      |> Enum.reject(&MapSet.member?(exclude, &1))
      |> Enum.reject(&MapSet.member?(seen, &1))
      |> Enum.uniq()

    runtime_closure(
      Enum.reduce(discovered, seen, &MapSet.put(&2, &1)),
      discovered,
      lib_dir,
      exclude
    )
  end

  defp app_deps(lib_dir, app) do
    app_file = Path.join([lib_dir, app, "ebin", "#{app}.app"])

    with true <- File.regular?(app_file),
         {:ok, [{:application, _name, props}]} <- :file.consult(String.to_charlist(app_file)) do
      required = Keyword.get(props, :applications, []) ++ Keyword.get(props, :included_applications, [])
      optional = Keyword.get(props, :optional_applications, [])

      (required ++ optional)
      |> Enum.map(&to_string/1)
      |> Enum.filter(&File.dir?(Path.join([lib_dir, &1, "ebin"])))
    else
      _missing_or_otp_app -> []
    end
  end

  defp all_chunks(binary) do
    case :beam_lib.all_chunks(binary) do
      {:ok, module, chunks} -> {:ok, module, chunks}
      {:error, :beam_lib, reason} -> {:error, {:invalid_beam, reason}}
    end
  end

  defp beam_md5(binary) do
    case :beam_lib.md5(binary) do
      {:ok, result} -> {:ok, result}
      {:error, :beam_lib, reason} -> {:error, {:invalid_beam, reason}}
    end
  end

  defp hash_chunks(sorted_chunks) do
    state =
      Enum.reduce(sorted_chunks, :crypto.hash_update(:crypto.hash_init(:sha256), @hash_domain), fn
        {id, data}, acc ->
          id_bin = IO.iodata_to_binary(id)

          :crypto.hash_update(acc, [
            id_bin,
            <<byte_size(data)::unsigned-big-64>>,
            data
          ])
      end)

    :crypto.hash_final(state) |> Base.encode16(case: :lower)
  end
end
