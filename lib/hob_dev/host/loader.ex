defmodule HobDev.Host.Loader do
  @moduledoc """
  Puts a push into the running VM: all of it, or none of it and the reasons.

  Everything that can be checked is checked for the whole push before anything changes, and the
  modules then replace their old versions in one step (`:code.finish_loading/1`). So a running
  process never calls from a new module into an old one of the same push.

  Two things are left out of that step:

  - A module that calls `:erlang.load_nif/2` and is already loaded. A VM can't swap native code
    safely, so the old version stays, and the answer says that a restart is needed. mob does the same.
  - A module with an `@on_load` function, which the VM only loads one at a time. These follow the
    others. If its function fails, that module isn't loaded and the answer says so.

  ## What the check of the hashes is worth

  The VM believes what it loads. A module with a single byte of its code changed can make it end, or take
  memory without limit, already while loading. So no byte of a push reaches the VM's loader before the
  SHA-256 of every module in it is right. That protects against damage on the way and tampering. It
  doesn't protect against the sender: one that is trusted can send a broken module with the right hash,
  and that takes this program down.

  ## Atoms

  A module can't be loaded without making atoms of the names in it. The VM never frees an atom, and stops
  when its table of them is full. So the names a push brings are counted first, each once: those in the
  modules' own tables, in their literals, and in what `module_info/1` returns. None becomes an atom
  unless all of them together would leave a tenth of the VM's table free. Atoms that a module makes when
  its code runs, as `String.to_atom/1` does, can't be counted.

  ## What a push can't touch

  A module is replaced if a push brought it, or if it is one of the app's own build (`adopt/1`): the app
  itself and its dependencies given as a path. One that the VM has from anywhere else, or could load from
  another file, belongs to Erlang, Elixir, hob_dev or a dependency nobody edits here.

  Only a module that a push brought is deleted, and only if the app's build has none of that name. The VM
  would load that one's file again at the next call.

  ## What is here

  The list of pushed modules lives as long as they do, which is as long as the VM. A host that is started
  again finds both.
  """

  alias HobDev.Push.{BeamFile, Diff, Manifest, Protocol}

  # Stands where the VM keeps the path of a module's file, and marks the module as pushed.
  @origin ~c"pushed by hob_dev"

  @typedoc """
  The modules of the app's own build, by name: the file each is loaded from, and its content hash. The hash is
  zeros if the VM runs something else than what is in the file, or doesn't have the module.
  """
  @type built :: %{String.t() => %{file: Path.t(), hash: <<_::256>>}}

  @type outcome :: %{
          loaded: [{String.t(), <<_::128>>}],
          deleted: [String.t()],
          not_loaded: [Protocol.named_text()]
        }

  @doc """
  Takes the modules in the given `ebin` directories for the app's own, and loads them all.

  Under Mix the VM loads a module when it is first called, from the file as it is then. Someone may have
  compiled again by that time. Loaded now, what the VM runs is what is said here.
  """
  @spec adopt([Path.t()]) :: {:ok, built()} | {:error, {Path.t(), term()}}
  def adopt(dirs) do
    with {:ok, read} <- read_each(dirs) do
      # One whose @on_load function fails stays out. A push then sends it, and is told why it fails.
      :code.ensure_modules_loaded(for {_dir, name, _entry} <- read, do: String.to_atom(name))

      {:ok,
       for {dir, name, entry} <- read, into: %{} do
         module = String.to_existing_atom(name)
         as_built? = loaded?(module) and running_md5(module) == entry.md5
         hash = if as_built?, do: entry.hash, else: <<0::256>>
         {name, %{file: Path.join(dir, name <> ".beam"), hash: hash}}
       end}
    end
  end

  defp read_each(dirs) do
    Enum.reduce_while(dirs, {:ok, []}, fn dir, {:ok, read} ->
      case Manifest.from_dirs([dir]) do
        {:ok, modules} -> {:cont, {:ok, for({name, e} <- modules, do: {dir, name, e}) ++ read}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc "The app's modules in this VM: those of its own build, with what pushes have changed since."
  @spec manifest(built()) :: Manifest.t()
  def manifest(built) do
    built |> Map.new(fn {name, %{hash: hash}} -> {name, hash} end) |> Map.merge(pushed())
  end

  defp pushed, do: :persistent_term.get(__MODULE__, %{})

  @doc """
  Loads and deletes what a push asks for.

  `:outdated` means that the modules here aren't the ones the push was made for, because another came
  first. `{:refused, problems}` means that something is wrong with it. In both cases nothing was loaded or
  deleted.
  """
  @spec apply_push(Protocol.push(), built()) ::
          {:ok, outcome()} | :outdated | {:refused, [Protocol.named_text(), ...]}
  def apply_push(%{base: base} = push, built) do
    if Manifest.digest(manifest(built)) == base, do: load(push, built, pushed()), else: :outdated
  end

  defp load(%{modules: sent, delete: delete}, built, pushed) do
    with :ok <- each_once(Enum.map(sent, & &1.name) ++ delete),
         read = Enum.map(sent, &Map.put(&1, :read, BeamFile.read(&1.beam))),
         :ok <- find_problems(read, &damage/1),
         :ok <- room_for_atoms(read),
         modules = Enum.map(read, &describe/1),
         :ok <- find_problems(modules, &ownership(&1, built)),
         :ok <- find_problems(delete, &undeletable(&1, built, pushed)),
         deleted = Enum.map(delete, &String.to_existing_atom/1),
         :ok <- find_problems(Enum.map(modules, & &1.module) ++ deleted, &lingering/1),
         {stuck, loadable} = Enum.split_with(modules, &(&1.native? and loaded?(&1.module))),
         {:ok, prepared, single} <- prepare(loadable),
         :ok <- finish(prepared) do
      failed = for item <- single, not load_single?(item), do: item.module
      Enum.each(deleted, &delete/1)

      not_loaded =
        Enum.map(
          stuck,
          &{&1.name,
           "it calls native code, which a running program can't replace. Update the project on the " <>
             "target, build it there and start it again"}
        ) ++
          Enum.map(
            failed,
            &{Atom.to_string(&1),
             "its @on_load function failed. Is its native library built here?"}
          )

      now_loaded = Enum.reject(loadable, &(&1.module in failed))
      gone = Enum.reject(delete, &loaded?(String.to_existing_atom(&1)))

      outcome = %{
        loaded: Enum.map(now_loaded, &{&1.name, running_md5(&1.module)}),
        deleted: gone,
        not_loaded: not_loaded
      }

      loaded = Map.new(now_loaded, &{&1.name, &1.hash})
      :persistent_term.put(__MODULE__, Diff.apply_to(pushed, gone, loaded))
      {:ok, outcome}
    end
  end

  # The problems `check` finds, which returns a text or nil for each item.
  defp find_problems(items, check) do
    case for item <- items, text = check.(item), do: {name(item), text} do
      [] -> :ok
      problems -> {:refused, problems}
    end
  end

  defp name(%{name: name}), do: name
  defp name(module) when is_atom(module), do: Atom.to_string(module)
  defp name(name) when is_binary(name), do: name

  defp each_once(names) do
    case Enum.uniq(names -- Enum.uniq(names)) do
      [] -> :ok
      repeated -> {:refused, Enum.map(repeated, &{&1, "the push names it more than once"})}
    end
  end

  defp damage(%{name: name, sha256: sha256, beam: beam, read: read}) do
    cond do
      :crypto.hash(:sha256, beam) != sha256 ->
        "what arrived isn't what was announced: the SHA-256 differs"

      read == {:error, :not_a_module} ->
        "it isn't a compiled module, or one compiled by OTP 27 or earlier"

      elem(read, 1).name != name ->
        "the module inside has another name, #{elem(read, 1).name}"

      true ->
        nil
    end
  end

  defp room_for_atoms([]), do: :ok

  defp room_for_atoms([first | _more] = read) do
    limit = :erlang.system_info(:atom_limit)
    used = :erlang.system_info(:atom_count)

    added =
      read
      |> Enum.reduce(MapSet.new(), fn %{read: {:ok, %{atoms: atoms}}}, all ->
        MapSet.union(all, atoms)
      end)
      |> MapSet.size()

    if used + added <= limit - div(limit, 10) do
      :ok
    else
      text =
        "the push may add #{added} atoms, and this VM has #{used} of at most #{limit}. " <>
          "Restart the target"

      {:refused, [{first.name, text}]}
    end
  end

  # From here on the names of the modules are atoms.
  defp describe(%{name: name, beam: beam, read: {:ok, %{chunks: chunks, native?: native?}}}) do
    hash = Manifest.content_hash(chunks)
    %{module: String.to_atom(name), name: name, beam: beam, hash: hash, native?: native?}
  end

  defp ownership(%{module: module, name: name}, built) do
    case :code.which(module) do
      :non_existing -> nil
      @origin -> nil
      file -> if not own_file?(file, built[name]), do: "it isn't the app's: #{origin(file)}"
    end
  end

  # Also `:preloaded` and `:cover_compiled`, which are no files.
  defp own_file?(file, %{file: own}) when is_list(file),
    do: Path.expand(List.to_string(file)) == Path.expand(own)

  defp own_file?(_file, _not_built), do: false

  defp origin(file) when is_list(file), do: "the target has it from #{file}"
  defp origin(other), do: "on the target it is #{other}"

  defp undeletable(name, built, pushed) do
    cond do
      is_map_key(built, name) -> "it can't be deleted: it is in the target's own build"
      not is_map_key(pushed, name) -> "it can't be deleted: no push put it here"
      true -> nil
    end
  end

  # A VM keeps two versions of a module, the new one and the one before it. Loading a third would
  # kill the processes still running the oldest.
  defp lingering(module) do
    :code.soft_purge(module)

    if :erlang.check_old_code(module) do
      "a process still runs the version before the current one, and loading another would kill it. " <>
        "End that process or restart the target"
    end
  end

  defp prepare(modules) do
    case :code.prepare_loading(Enum.map(modules, &{&1.module, @origin, &1.beam})) do
      {:ok, prepared} -> {:ok, prepared, []}
      {:error, errors} -> set_aside(modules, Map.new(errors))
    end
  end

  # The VM names every module with an @on_load function once all the others are in order.
  defp set_aside(modules, errors) do
    case for {module, reason} <- errors, reason != :on_load_not_allowed, do: {module, reason} do
      [] ->
        {single, together} = Enum.split_with(modules, &is_map_key(errors, &1.module))
        with {:ok, prepared, []} <- prepare(together), do: {:ok, prepared, single}

      real ->
        {:refused, not_loadable(real)}
    end
  end

  defp finish(prepared) do
    with {:error, errors} <- :code.finish_loading(prepared), do: {:refused, not_loadable(errors)}
  end

  defp not_loadable(errors) do
    for {module, reason} <- errors,
        do: {Atom.to_string(module), "this VM can't load it: #{reason}"}
  end

  defp load_single?(%{module: module, beam: beam}),
    do: :code.load_binary(module, @origin, beam) == {:module, module}

  defp loaded?(module), do: :erlang.module_loaded(module)

  # What `module.module_info(:md5)` returns, without running code of the module in this process.
  defp running_md5(module), do: :erlang.get_module_info(module, :md5)

  # Processes inside a deleted module go on in its old code. The purge frees it if there are none.
  defp delete(module) do
    :code.delete(module)
    :code.soft_purge(module)
  end
end
