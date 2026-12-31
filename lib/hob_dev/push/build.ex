defmodule HobDev.Push.Build do
  @moduledoc """
  The Mix project this runs in, as two machines compare it: which app it is, what it is built from, and
  where the modules are that a push may replace.

  Those are the modules of the app itself and of its dependencies given as a path, which are in the
  author's hands as the app is. Every other dependency has to be the same on both machines already:
  `mix.lock` is what says so. Erlang, Elixir and hob_dev are never among them.
  """

  alias HobDev.Push.{Manifest, Version}

  defstruct app: nil, project: <<0::256>>, deps: %{}, dirs: %{}, native: nil

  @typedoc """
  `project` is a hash of `mix.exs`, and `deps` has one of each dependency's entry in `mix.lock`, or zeros for
  one given as a path. `dirs` has the `ebin` directories of the apps a push may replace, by name.
  """
  @type t :: %__MODULE__{
          app: String.t() | nil,
          project: <<_::256>>,
          deps: %{String.t() => <<_::256>>},
          dirs: %{String.t() => Path.t()},
          native: Version.native() | nil
        }

  @doc "The project of the running Mix task, which has to be compiled."
  @spec current(Version.native() | nil) :: {:ok, t()} | {:error, {Path.t(), term()}}
  def current(native) do
    app = Mix.Project.config()[:app]
    build_path = Mix.Project.build_path()

    with {:ok, needed} <- Manifest.needed(build_path, app, wanted(app)) do
      scms = Mix.Project.deps_scms()
      lock = Mix.Dep.Lock.read()
      # It is no part of any app, also where someone made it one.
      deps = needed -- [app, :hob_dev]
      replaceable = [app | Enum.filter(deps, &(scms[&1] == Mix.SCM.Path))]

      {:ok,
       %__MODULE__{
         app: Atom.to_string(app),
         project: Mix.Project.project_file() |> File.read!() |> text_hash(),
         deps: Map.new(deps, &{Atom.to_string(&1), lock_hash(lock[&1])}),
         dirs: Map.new(replaceable, &{Atom.to_string(&1), Manifest.ebin(build_path, &1)}),
         native: native
       }}
    end
  end

  # What the project, and its dependencies given as a path, want now. Mix writes an app's `.app` file again if
  # `mix.exs` is newer, not if a variable that `mix.exs` reads has changed, so the file may lack one.
  defp wanted(app) do
    deps = Mix.Dep.cached()

    by_path =
      for %{scm: Mix.SCM.Path} = dep <- deps, into: %{}, do: {dep.app, at_run_time(dep.deps)}

    Map.put(by_path, app, deps |> Enum.filter(& &1.top_level) |> at_run_time())
  end

  # As Mix chooses them for the file. One with `app: false` has no such file.
  defp at_run_time(deps) do
    for %{app: app, opts: opts} <- deps, opts[:runtime] != false, opts[:app] != false, do: app
  end

  # Git may write other line ends on Windows.
  defp text_hash(text), do: hash(String.replace(text, "\r\n", "\n"))

  defp lock_hash(nil), do: <<0::256>>
  defp lock_hash(entry), do: hash(:erlang.term_to_binary(entry, [:deterministic]))

  defp hash(data), do: :crypto.hash(:sha256, data)

  @doc "What the other machine is told of this one before any module is sent."
  @spec version(t()) :: Version.t()
  def version(%__MODULE__{} = build) do
    %{Version.current(build.native) | app: build.app, project: build.project, deps: build.deps}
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
