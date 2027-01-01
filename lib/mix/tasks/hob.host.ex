defmodule Mix.Tasks.Hob.Host do
  @shortdoc "Starts the app and lets another machine push changes into it"
  @moduledoc """
  Starts the app of this project, as `mix run --no-halt` does, and takes changes from development machines
  that are paired with this one (`mix hob.push`). Run it in a terminal of the desktop, so that the app can
  open its windows. The page is `docs/push.md`.

      mix hob.host                          # for programs on this machine only
      mix hob.host --network                # for machines on the same network
      mix hob.host --address 192.168.1.20   # the same, if this machine has several addresses
      mix hob.host --network --pair         # and lets one more machine in
      mix hob.host --forget laptop          # takes nothing from that machine any more

  **Whoever is paired can run any code here, as you.** The words that `--pair` shows let one machine in, once.
  They end after five wrong tries or five minutes, and no others are shown unless you start this again.

  What is pushed is in the memory of this program only. Started again, the app is the one that is built
  here. So the app goes on when its last window is closed, also where it would end otherwise: Enter in this
  terminal opens its first windows again.

  ## Options

    * `--network` — listen on this machine's private address, if it has only one
    * `--address ADDRESS` — listen on this one of its private addresses, with a port if it isn't to be
      4051: `192.168.1.20:4060`
    * `--pair` — show three words for one machine to pair with
    * `--forget NAME` — forget a machine, by its name or the beginning of its key, and end

  Without the first two it listens on 127.0.0.1. None of this is remembered for the next start.
  """

  use Mix.Task

  alias HobDev.Host
  alias HobDev.Host.Trust
  alias HobDev.Push.{Address, Explain, Targets}

  @switches [network: :boolean, address: :string, pair: :boolean, forget: :string]
  @usage "usage: mix hob.host [--network | --address ADDRESS] [--pair]\n       mix hob.host --forget NAME"

  @impl Mix.Task
  def run(args) do
    case OptionParser.parse(args, strict: @switches) do
      {[forget: name], [], []} -> forget(name)
      {options, [], []} -> start(address!(Map.new(options)), Keyword.get(options, :pair, false))
      _other -> Mix.raise(@usage)
    end
  end

  defp address!(%{forget: _name}), do: Mix.raise(@usage)
  defp address!(%{network: true, address: _address}), do: Mix.raise(@usage)
  defp address!(%{network: true}), do: own!(:network, Targets.default_port())
  defp address!(%{address: text}), do: parse!(text)
  defp address!(_loopback), do: {{127, 0, 0, 1}, Targets.default_port()}

  defp parse!(text) do
    case Address.parse(text, Targets.default_port()) do
      {:ok, {ip, port}} -> own!(ip, port)
      :error -> Mix.raise("#{text} isn't an address, such as 192.168.1.20 or 192.168.1.20:4060.")
    end
  end

  # Asked before the app starts. The host asks again.
  defp own!(wanted, port) do
    case Address.to_listen_on(wanted, Address.own()) do
      {:ok, ip} -> {ip, port}
      {:error, reason} -> Mix.raise(refusal(reason))
    end
  end

  defp start({ip, port}, pair?) do
    Mix.HobApp.check_project!("mix hob.host")
    # An app may read them, and these aren't its own.
    System.argv([])
    Mix.Task.run("app.config")
    Mix.HobApp.use_open_protocols()
    Mix.HobApp.stay_running()

    reporter = spawn_link(&report/0)
    options = [dir: Host.default_dir(), ip: ip, port: port, build: Mix.HobApp.build!()]

    # Not linked: a mistake in the host isn't a reason to end the app somebody is using.
    case GenServer.start(Host, options ++ [notify: reporter]) do
      {:ok, host} ->
        send(reporter, {:watch, host})
        Mix.Task.run("app.start")
        introduce({ip, port}, host, pair?)
        keep_running(reporter)

      {:error, reason} ->
        Mix.raise(refusal(reason))
    end
  end

  defp keep_running(reporter) do
    if IEx.started?(), do: Process.unlink(reporter), else: reopen_at_enter()
    :ok
  end

  defp reopen_at_enter do
    case IO.gets("") do
      line when is_binary(line) ->
        with {:error, text} <- Mix.HobApp.reopen(), do: say([:red, text])
        reopen_at_enter()

      # Started without a terminal.
      _no_input ->
        Process.sleep(:infinity)
    end
  end

  defp introduce({ip, _port} = address, host, pair?) do
    text = Address.to_text(address, Targets.default_port())

    whom =
      case Address.kind(ip) do
        :loopback -> "for programs on this machine only. Others need --network"
        _network -> "for machines on this network"
      end

    say("The app is running, and changes are taken on #{text}, #{whom}.")
    trusted = Enum.map(Enum.sort(peers()), fn {_key, name} -> name end)

    cond do
      pair? -> show_words(Address.kind(ip), text, Host.open_pairing(host))
      trusted == [] -> say("No machine may send any yet. Start this with --pair to let one in.")
      true -> :ok
    end

    if trusted != [], do: say("Paired with this machine: #{Enum.join(trusted, ", ")}.")

    if Mix.HobApp.can_reopen?(),
      do: say("The app goes on when its last window is closed. Press Enter to open it again.")

    say("Press Ctrl-C twice to end the app and this.")
  end

  defp show_words(kind, address, words) do
    where = if kind == :loopback, do: "In another terminal", else: "On the other machine"
    say("\n#{where}, in a project with hob_dev, type this:\n\n")
    say([:bright, "    mix hob.pair #{address} #{words}"])

    say(
      "\n\nIt works once, for five minutes. Whoever types it can then run any code here, as you.\n"
    )
  end

  # A process of its own, as events come while the app is still starting.
  defp report do
    receive do
      {:watch, host} -> Process.monitor(host)
      {Host, event} -> event(event)
      {:DOWN, _ref, :process, _host, reason} -> say([:red, ended(reason)])
    end

    report()
  end

  defp ended(reason) do
    "Changes aren't taken any more: #{Exception.format_exit(reason)}. The app goes on. End it and start " <>
      "this again to push to it."
  end

  defp event({:paired, name}) do
    say([
      :green,
      "Paired with #{name}. It can push to this machine now, and the words are used up."
    ])
  end

  defp event({:pairing_over, reason}) do
    why =
      case reason do
        :last_try -> "There were five wrong tries"
        :time_over -> "The five minutes are over"
        :not_saved -> "The key of the other machine couldn't be written down"
      end

    say([
      :yellow,
      "#{why}: the words above don't work any more. Start this again with --pair for others."
    ])
  end

  defp event({:pushed, name, outcome}) do
    say("#{name} sent a change, in memory only:")
    for {module, _md5} <- outcome.loaded, do: say("  #{Explain.module(module)}")
    for module <- outcome.deleted, do: say("  #{Explain.module(module)} (deleted)")

    for {module, text} <- outcome.not_loaded,
        do: say([:red, "  #{Explain.module(module)}: #{text}"])

    for problem <- Mix.HobApp.draw_again(),
        do: say([:red, "  A window can't be drawn with it:\n#{problem}"])
  end

  defp refusal({:not_private, ip}) do
    "This doesn't listen on #{:inet.ntoa(ip)}: only on an address of a network at home or at work, never " <>
      "on a public one or on all of them."
  end

  defp refusal({:not_this_machine, ip}), do: "#{:inet.ntoa(ip)} isn't an address of this machine."

  defp refusal(:no_private_address) do
    "This machine has no address of a network at home or at work. Is it connected?"
  end

  defp refusal({:choose_address, addresses}) do
    "This machine has several addresses, or one that a VPN or an internet provider gave. Take the one the " <>
      "other machine is on the same network with:\n\n" <>
      Enum.map_join(addresses, "\n", &"    mix hob.host --address #{:inet.ntoa(&1)}")
  end

  defp refusal(:eaddrinuse) do
    "Another program uses this port, perhaps another `mix hob.host`. End it, or take another port: " <>
      "`--address 192.168.1.20:4060`, with your address."
  end

  defp refusal({:open_to_others, path}) do
    "Others can read or write #{path}, so the keys in it may not be yours alone. Take these rights away."
  end

  defp refusal({:damaged, path}) do
    "#{path}, this machine's key, is damaged. If you delete it, every machine has to pair again."
  end

  defp refusal({reason, path}) when is_atom(reason) and is_binary(path),
    do: "Can't use #{path}: #{:file.format_error(reason)}."

  defp refusal(reason), do: "Can't start: #{inspect(reason)}"

  defp forget(name) do
    peers = peers()

    found =
      for {key, label} <- peers,
          label == name or (byte_size(name) >= 6 and String.starts_with?(key, name)),
          do: {key, label}

    case found do
      [{key, label}] ->
        case Trust.forget(trust_dir(), key) do
          :ok ->
            say(
              "#{label} can't push to this machine any more, also not to an app that is running."
            )

          {:error, reason} ->
            Mix.raise("#{label} is still trusted: #{:file.format_error(reason)}.")
        end

      [] ->
        Mix.raise("No machine called #{name} is paired with this one.#{list(peers)}")

      several ->
        Mix.raise("Several are called that. Give the beginning of a key instead.#{list(several)}")
    end
  end

  defp list(peers) when peers in [[], %{}], do: ""

  defp list(peers) do
    "\n\n" <>
      Enum.map_join(peers, "\n", fn {key, name} -> "    #{name}  #{String.slice(key, 0, 12)}" end)
  end

  defp peers do
    case Trust.peers(trust_dir()) do
      {:ok, peers} -> peers
      {:error, :enoent} -> %{}
      {:error, reason} -> Mix.raise(refusal({reason, trust_dir()}))
    end
  end

  defp trust_dir, do: Host.trust_dir(Host.default_dir())

  defp say(text), do: Mix.shell().info(text)
end
