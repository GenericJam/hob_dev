defmodule Mix.Tasks.Hob.Release do
  @shortdoc "Makes the packages people install, for the system this runs on"
  @moduledoc """
  Builds the app's production release and packages it for the system this runs on: a `.deb` and a
  tarball on Linux, a disk image on macOS, an installer and a zip on Windows.

      mix hob.release            # check, build, and put the packages in dist/
      mix hob.release --check    # only check, and build nothing

  It first checks what can be known, and reports all that is missing at once. An id that is still
  the placeholder of a new project (`com.example.` or `com.example-`) is refused. The publisher and
  the options for each system are in `hob.exs`, beside `mix.exs`. The page is `docs/release.md`.

  It can't package for another system: a release carries the Erlang and the native libraries of
  the one it was built on. Run it on each.

  The exit status is 0 only if the packages are there or, with `--check`, nothing is missing.
  """

  use Mix.Task

  alias HobDev.Release
  alias HobDev.Release.{Build, Config, Facts, Icons}

  @output_dir "dist"

  @impl Mix.Task
  def run(args) do
    only_check? = parse!(args)
    system = ok!(Release.system())
    project = Mix.Project.config()

    if Mix.Project.get() == nil or Mix.Project.umbrella?(project),
      do: Mix.raise("Run mix hob.release in the folder of the app, where its mix.exs is.")

    if only_check?,
      do: check!(system, project),
      else: alone(fn -> make(system, project) end)

    :ok
  end

  defp make(system, project) do
    {app, options} = check!(system, project)
    Mix.shell().info("Building the release...")

    system
    |> Release.run(app, @output_dir, options, &Build.run(project, &1))
    |> ok!()
    |> report()
  end

  # Two runs would delete each other's build, and mix their packages in dist/. The lock is the one
  # Mix takes for its own builds. It ends with this process, however that ends.
  defp alone(fun) do
    Mix.Sync.Lock.with_lock(["mix hob.release in ", File.cwd!()], fun,
      on_taken: fn os_pid ->
        Mix.raise(
          "Another mix hob.release is working on this project, as process #{os_pid}. " <>
            "This one did nothing. Run it again when the other has ended."
        )
      end
    )
  end

  defp parse!(args) do
    case OptionParser.parse(args, strict: [check: :boolean]) do
      {options, [], []} ->
        Keyword.get(options, :check, false)

      _other ->
        Mix.raise(
          "usage: mix hob.release [--check]\n\nIt packages for the system it runs on and no " <>
            "other, because a release carries that system's Erlang and native libraries."
        )
    end
  end

  defp check!(system, project) do
    identity = with :ok <- compile(), do: identity(project[:app])
    {settings, config_problems} = Config.read("hob.exs")
    {app, fact_problems} = Facts.gather(system, project, identity, settings)
    options = settings[system] || []

    icon_name =
      case identity do
        {:ok, identity} -> identity.id
        {:error, _sentence} -> nil
      end

    problems =
      fact_problems ++
        config_problems ++
        Icons.problems(system, ".", icon_name) ++ Release.machine_problems(system, options)

    if problems != [] do
      Mix.raise(
        "The packages for #{Release.name(system)} can't be made yet. Missing or wrong:\n\n" <>
          list(problems) <> "\n\nNothing was built."
      )
    end

    Mix.shell().info(
      "Everything that can be checked first is there: #{app.name} #{app.version} " <>
        "(#{app.identifier}), for #{Release.name(system)}."
    )

    warnings =
      Facts.warnings(app) ++ Icons.warnings(".") ++ Release.warnings(system, app, options)

    print("Before you build:", warnings)
    {app, options}
  end

  defp compile do
    case Mix.Task.run("compile", ["--return-errors"]) do
      {:error, _diagnostics} ->
        {:error, "The app doesn't compile, so its identity isn't known. The errors are above."}

      _compiled ->
        :ok
    end
  end

  # The only place that knows how hob keeps an app's identity.
  defp identity(otp_app) do
    modules =
      case Hob.Application.modules(otp_app) do
        {:ok, modules} -> modules
        :not_compiled -> []
      end

    answers =
      for module <- modules, function_exported?(module, :identity, 0), do: ask_identity(module)

    problems = for {:error, sentence} <- answers, do: sentence
    found = for {:ok, identity} <- answers, do: identity

    case {problems, Enum.uniq(found)} do
      {[], [identity]} ->
        {:ok, identity}

      {[], []} ->
        {:error,
         "No module that uses Hob.Application says what the app is called. Give it one: " <>
           ~s|def identity, do: Hob.Application.Identity.new!(id: "org.my-domain.my-app", name: "My App")|}

      {[], several} ->
        {:error,
         "The app's modules have several identities, and a package has one: " <>
           Enum.map_join(several, ", ", &"#{&1.name} (#{&1.id})")}

      {problems, _found} ->
        {:error, Enum.join(problems, "\n")}
    end
  end

  defp ask_identity(module) do
    case module.identity() do
      %Hob.Application.Identity{} = identity ->
        Hob.Application.Identity.validate!(identity)
        {:ok, %{id: identity.id, name: identity.name}}

      _other ->
        {:error,
         "#{inspect(module)}.identity/0 doesn't return an identity. It has to end in " <>
           "Hob.Application.Identity.new!(id: ..., name: ...)."}
    end
  rescue
    # Any, because it is the app's own code. The rest of the report is still worth having.
    error ->
      where =
        Enum.map_join(Enum.take(__STACKTRACE__, 3), "\n", &Exception.format_stacktrace_entry/1)

      {:error,
       "#{inspect(module)}.identity/0 fails with #{inspect(error.__struct__)}: " <>
         "#{Exception.message(error)}\n#{where}"}
  end

  defp report(result) do
    files =
      for file <- result.files do
        path = Path.relative_to_cwd(file.path)
        "#{path}\n#{megabytes(file.size)} MB, #{file.size} bytes\nSHA-256 #{file.sha256}"
      end

    print("Made:", files)
    print("Note:", result.notes)
    print("Warnings:", result.warnings)
    print("Not checked:", result.unchecked)
  end

  defp megabytes(size), do: :erlang.float_to_binary(size / 1_000_000, decimals: 1)

  defp print(_title, []), do: :ok
  defp print(title, items), do: Mix.shell().info("\n#{title}\n\n#{list(items)}")

  defp list(items),
    do: Enum.map_join(items, "\n", &("  * " <> String.replace(&1, ~r/\n(?!\n)/, "\n    ")))

  defp ok!({:ok, value}), do: value
  defp ok!({:error, sentence}), do: Mix.raise(sentence <> "\n\nNo packages were made.")
end
