defmodule HobDev.Push.Build do
  @moduledoc """
  The Mix project this runs in, as two machines compare it: which app it is, what it is built from, and
  where the modules are that a push may replace.

  Those are the modules of the app itself and of its dependencies given as a path, which are in the
  author's hands as the app is. Every other dependency has to be the same on both machines already:
  `mix.lock` is what says so. Erlang, Elixir and hob_dev are never among them.
  """

  alias HobDev.Push.{Manifest, Version}

  defstruct app: nil, project: <<0::256>>, deps: %{}, left_out: %{}, dirs: %{}, native: nil

  @typedoc """
  `project` is a hash of `mix.exs`, and `deps` has one of each dependency's entry in `mix.lock`, or zeros for
  one given as a path. `left_out` has the same for those that the project's files name and Mix doesn't ask
  for here: as a rule because `mix.exs` wants them on another system only. `dirs` has the `ebin` directories of the apps a push may replace, by name.
  """
  @type t :: %__MODULE__{
          app: String.t() | nil,
          project: <<_::256>>,
          deps: %{String.t() => <<_::256>>},
          left_out: %{String.t() => <<_::256>>},
          dirs: %{String.t() => Path.t()},
          native: Version.native() | nil
        }

  @doc "The project of the running Mix task, which has to be compiled."
  @spec current(Version.native() | nil) :: {:ok, t()} | {:error, {Path.t(), term()}}
  def current(native) do
    app = Mix.Project.config()[:app]
    build_path = Mix.Project.build_path()

    with {:ok, needed} <- Manifest.needed(build_path, app) do
      scms = Mix.Project.deps_scms()
      lock = Mix.Dep.Lock.read()
      # It is no part of any app, also where someone made it one.
      deps = needed -- [app, :hob_dev]
      source = File.read!(Mix.Project.project_file())
      replaceable = [app | Enum.filter(deps, &(scms[&1] == Mix.SCM.Path))]

      {:ok,
       %__MODULE__{
         app: Atom.to_string(app),
         project: text_hash(source),
         deps: Map.new(deps, &{Atom.to_string(&1), lock_hash(lock[&1])}),
         left_out: left_out(source, lock, [app | Map.keys(scms)] ++ declared()),
         dirs: Map.new(replaceable, &{Atom.to_string(&1), Manifest.ebin(build_path, &1)}),
         native: native
       }}
    end
  end

  # Also those that Mix leaves out for the environment, which no system has while the app runs.
  defp declared, do: Enum.map(Mix.Project.config()[:deps] || [], &elem(&1, 0))

  # `mix.exs` has the names of every system's dependencies, wherever in it they stand, and `mix.lock` has their
  # entries, with what each of them needs. An entry that nothing leads to is of a dependency that was removed.
  @doc false
  @spec left_out(String.t(), map(), [atom()]) :: %{String.t() => <<_::256>>}
  def left_out(source, lock, known) do
    {_ast, named} = source |> Code.string_to_quoted!() |> Macro.prewalk(%{}, &name_dependency/2)
    direct = for {name, path?} <- named, path? or is_map_key(lock, name), do: name

    for name <- with_needs(direct, lock, MapSet.new(known), []),
        into: %{},
        do: {Atom.to_string(name), lock_hash(lock[name])}
  end

  defp name_dependency({name, options} = node, named) when is_atom(name),
    do: {node, Map.put(named, name, path?(options))}

  defp name_dependency({:{}, _meta, [name, _version, options]} = node, named) when is_atom(name),
    do: {node, Map.put(named, name, path?(options))}

  defp name_dependency(node, named), do: {node, named}

  defp path?(options) do
    Keyword.keyword?(options) and (is_binary(options[:path]) or options[:in_umbrella] == true)
  end

  defp with_needs([], _lock, _seen, found), do: found

  defp with_needs([name | rest], lock, seen, found) do
    if name in seen,
      do: with_needs(rest, lock, seen, found),
      else: with_needs(needs(lock[name]) ++ rest, lock, MapSet.put(seen, name), [name | found])
  end

  # An entry of git's doesn't say.
  defp needs(entry) when elem(entry, 0) == :hex and tuple_size(entry) > 5,
    do: Enum.map(elem(entry, 5), &elem(&1, 0))

  defp needs(_git_or_path), do: []

  # Git may write other line ends on Windows.
  defp text_hash(text), do: hash(String.replace(text, "\r\n", "\n"))

  defp lock_hash(nil), do: <<0::256>>
  defp lock_hash(entry), do: hash(:erlang.term_to_binary(entry, [:deterministic]))

  defp hash(data), do: :crypto.hash(:sha256, data)

  @doc "What the other machine is told of this one before any module is sent."
  @spec version(t()) :: Version.t()
  def version(%__MODULE__{} = build) do
    %{
      Version.current(build.native)
      | app: build.app,
        project: build.project,
        deps: build.deps,
        left_out: build.left_out
    }
  end

  @doc "The modules in `dirs`, by app."
  @spec read(t()) :: {:ok, %{String.t() => Manifest.modules()}} | {:error, {Path.t(), term()}}
  def read(%__MODULE__{dirs: dirs}) do
    Enum.reduce_while(dirs, {:ok, %{}}, fn {app, dir}, {:ok, read} ->
      case Manifest.from_dirs([dir]) do
        {:ok, modules} -> {:cont, {:ok, Map.put(read, app, modules)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end
end
