defmodule Mix.Tasks.Hob.Push do
  @shortdoc "Compiles, and sends what changed into the app running on other machines"
  @moduledoc """
  Compiles this project and sends the modules that changed to the targets, where the app goes on running with
  its state:

      mix hob.push                   # to every target
      mix hob.push windows macos     # to these

  A target is a machine that runs `mix hob.host` in the same project and is paired with this one (`mix
  hob.pair`). What is sent are the modules of the app and of its dependencies given as a path. A first push to
  a target that was built from the same files sends nothing.

  **A push is in the memory of the running app only.** Started again, the app there is the one that is built
  there. Native code, `priv` files, configuration and other dependencies aren't pushed: update the project
  on the target for these. The page is `docs/push.md`.

  ## Exit status

  0 only if each of the targets said that it runs every module as it is here, and has the dependencies they
  need. A target that is off, or that refuses, is named, and the others get the change all the same.
  """

  use Mix.Task

  alias HobDev.Push
  alias HobDev.Push.{Build, Explain, PrivateFile, Targets}
  alias Mix.Tasks.Hob.Pair

  @shown 6

  @impl Mix.Task
  def run(args) do
    names =
      case OptionParser.parse(args, strict: []) do
        {[], names, []} -> Enum.uniq(names)
        _other -> Mix.raise("usage: mix hob.push [NAME ...]")
      end

    Mix.HobApp.check_project!("mix hob.push")
    dir = Targets.default_dir()
    targets = choose!(names, targets!(dir))
    identity = Pair.identity!(dir)

    Mix.Task.run("compile")
    build = Mix.HobApp.build!()
    modules = read!(build)

    # At the same time, so that one that is off doesn't hold up the others.
    results =
      targets
      |> Task.async_stream(
        fn {name, target} -> {name, push(target, identity, build, modules)} end,
        max_concurrency: map_size(targets),
        ordered: false,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, {name, result}} -> report(name, result) end)

    if Enum.any?(results, & &1.sent?) do
      say(
        "\nThis is in the memory of the running app only. When it is started again there, it is the one that " <>
          "is built there."
      )
    end

    if not Enum.all?(results, & &1.complete?), do: exit({:shutdown, 1})
    :ok
  end

  defp read!(build) do
    case Build.read(build) do
      {:ok, modules} -> modules
      {:error, {path, reason}} -> Mix.raise("Can't read #{path}: #{inspect(reason)}")
    end
  end

  defp choose!(names, targets) do
    cond do
      targets == %{} ->
        Mix.raise(
          "This machine isn't paired with a target yet. Start `mix hob.host --network --pair` on one, in this " <>
            "project."
        )

      unknown = Enum.find(names, &(not is_map_key(targets, &1))) ->
        known = targets |> Map.keys() |> Enum.sort() |> Enum.join(", ")
        Mix.raise("No target is called #{unknown}. There are: #{known}.")

      names == [] ->
        targets

      true ->
        Map.take(targets, names)
    end
  end

  defp push(target, identity, build, modules) do
    with {:ok, connection} <- Push.connect(target, identity, build) do
      # An app that the target doesn't have isn't sent. `notes` or `missing` names it.
      wanted =
        modules |> Map.take(connection.apps) |> Map.values() |> Enum.reduce(%{}, &Map.merge/2)

      result = Push.push(connection, wanted)
      Push.close(connection)
      {result, connection}
    end
  end

  defp report(name, {:error, reason}) when is_atom(reason) or is_tuple(reason) do
    fail(name, Explain.error(reason, name))
    %{complete?: false, sent?: false}
  end

  defp report(name, {result, %{notes: notes, missing: missing}}) do
    sent =
      case result do
        {:ok, summary} when missing == [] ->
          say([:green, name, :reset, "  ", done(summary)])
          summary

        {:ok, summary} ->
          say([:yellow, name, :reset, "  not complete: ", done(summary)])
          summary

        {:error, {:incomplete, summary, _problems} = reason} ->
          fail(name, Explain.error(reason, name))
          if summary.loaded != [], do: say("    What it has: #{done(summary)}")
          summary

        {:error, reason} ->
          fail(name, Explain.error(reason, name))
          %{loaded: [], deleted: [], left: []}
      end

    if sent.left != [],
      do: say("    Only in the build there, and left as it is: #{modules(sent.left)}")

    for note <- notes, do: say("    " <> Explain.sentences([note]))
    for text <- missing, do: say([:red, "    " <> Explain.sentences([text])])

    %{
      complete?: match?({:ok, _summary}, result) and missing == [],
      sent?: sent.loaded != [] or sent.deleted != []
    }
  end

  defp done(%{loaded: [], deleted: []}), do: "nothing to send: it runs what is here"

  defp done(%{loaded: loaded, deleted: deleted}) do
    [{loaded, "loaded"}, {deleted, "deleted"}]
    |> Enum.reject(fn {names, _what} -> names == [] end)
    |> Enum.map_join("; ", fn {names, what} -> "#{what} #{modules(names)}" end)
  end

  defp modules(names) do
    {shown, more} = names |> Enum.map(&Explain.module/1) |> Enum.sort() |> Enum.split(@shown)
    list = Enum.join(shown, ", ")
    if more == [], do: list, else: "#{list} and #{length(more)} more"
  end

  defp fail(name, text), do: say([:red, name, :reset, "  ", text])

  # In a folder that others can write to, the targets may not be this user's. There is none before the first.
  defp targets!(dir) do
    with result when result in [:ok, {:error, {:enoent, dir}}] <-
           PrivateFile.check_unwritable(dir),
         {:ok, targets} <- Targets.all(dir) do
      targets
    else
      {:error, reason} -> Mix.raise(Pair.problem(reason))
    end
  end

  defp say(text), do: Mix.shell().info(text)
end
