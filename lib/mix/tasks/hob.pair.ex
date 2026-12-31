defmodule Mix.Tasks.Hob.Pair do
  @shortdoc "Pairs this machine with a target that runs the app"
  @moduledoc """
  Pairs this machine with a target, once. On the target `mix hob.host --pair` shows the line to type here:

      mix hob.pair 192.168.1.20 ivory-tunnel-goat
      mix hob.pair 192.168.1.20 ivory tunnel goat --name studio-pc

      mix hob.pair                      # the targets this machine is paired with
      mix hob.pair --forget windows     # forgets one

  `--name` is what the target is called from then on, as in `mix hob.push studio-pc`: small letters, digits,
  `-` and `_`. Without it the target is called after its system: `windows`, `macos` or `linux`. A name
  that another target had goes to the new one.

  The targets belong to you and not to a project: a machine you paired with for one app can be pushed to from
  every other. If a target's address changes, pair again. The page is `docs/push.md`.
  """

  use Mix.Task

  alias HobDev.Push
  alias HobDev.Push.{Address, Explain, Identity, PrivateFile, Protocol, Targets}

  @usage "usage: mix hob.pair ADDRESS WORD WORD WORD [--name NAME]\n       mix hob.pair [--forget NAME]"

  @impl Mix.Task
  def run(args) do
    case OptionParser.parse(args, strict: [name: :string, forget: :string]) do
      {[], [], []} -> list()
      {[forget: name], [], []} -> forget(name)
      {[], [address | [_ | _] = words], []} -> pair(address, words, nil)
      {[name: name], [address | [_ | _] = words], []} -> pair(address, words, name)
      _other -> Mix.raise(@usage)
    end
  end

  defp pair(text, words, name) do
    if name != nil and not Targets.name?(name) do
      Mix.raise(
        "A target can't be called #{name}. Take up to 32 small letters, digits, - and _, with a letter or " <>
          "a digit first."
      )
    end

    address =
      case Address.parse(text, Targets.default_port()) do
        {:ok, address} ->
          address

        :error ->
          Mix.raise("#{text} isn't an address, such as 192.168.1.20 or 192.168.1.20:4060.")
      end

    dir = Targets.default_dir()
    identity = identity!(dir)

    case Push.pair(address, Enum.join(words, " "), identity, own_name()) do
      {:ok, target, system} -> save(dir, name, default_name(system), target)
      {:error, reason} -> Mix.raise(Explain.error(reason, text))
    end
  end

  @doc false
  @spec identity!(Path.t()) :: Identity.t()
  def identity!(dir) do
    with :ok <- PrivateFile.prepare_dir(dir),
         {:ok, identity} <- Identity.load_or_create(Path.join(dir, "identity.json")) do
      identity
    else
      {:error, reason} -> Mix.raise(problem(reason))
    end
  end

  defp default_name(:other), do: "target"
  defp default_name(system), do: Atom.to_string(system)

  # What the target lists this machine as.
  defp own_name do
    {:ok, name} = :inet.gethostname()
    name = List.to_string(name)
    if Protocol.label?(name), do: name, else: "another machine"
  end

  defp save(dir, name, default, target) do
    case Targets.save(dir, name, default, target) do
      {:ok, name, replaced?} ->
        if replaced?, do: say("#{name} was another target until now.")
        say([:green, "Paired. This target is called #{name}."])
        say("Push a change to it with: mix hob.push #{name}")

      {:error, reason} ->
        Mix.raise(
          "The target trusts this machine now, but it can't be kept here. #{problem(reason)}"
        )
    end
  end

  defp list do
    case targets!() do
      none when none == %{} ->
        say(
          "No targets yet. Start `mix hob.host --network --pair` on one, in the project of the app."
        )

      targets ->
        for {name, %{address: ip, port: port}} <- Enum.sort(targets),
            do: say("#{name}  #{Address.to_text({ip, port}, Targets.default_port())}")
    end
  end

  defp forget(name) do
    if is_map_key(targets!(), name) do
      case Targets.delete(Targets.default_dir(), name) do
        :ok ->
          say(
            "#{name} is forgotten here. It still trusts this machine, until `mix hob.host --forget " <>
              "#{own_name()}` is run there."
          )

        {:error, reason} ->
          Mix.raise("#{name} can't be forgotten: #{:file.format_error(reason)}.")
      end
    else
      Mix.raise("No target is called #{name}. `mix hob.pair` lists them.")
    end
  end

  defp targets! do
    case Targets.all(Targets.default_dir()) do
      {:ok, targets} -> targets
      {:error, reason} -> Mix.raise(problem(reason))
    end
  end

  @doc false
  @spec problem({atom(), Path.t()}) :: String.t()
  def problem({:damaged, path}) do
    "#{path} is damaged. If you delete it, pair again: with this target, or with every one if it is " <>
      "identity.json, this machine's key."
  end

  def problem({:open_to_others, path}),
    do:
      "Others can read or write #{path}, so what is in it may not be yours alone. Take these rights away."

  def problem({reason, path}), do: "Can't use #{path}: #{:file.format_error(reason)}."

  defp say(text), do: Mix.shell().info(text)
end
