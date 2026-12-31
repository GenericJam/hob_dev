defmodule HobDev.TestSupport.ScratchApp do
  @moduledoc """
  A small hob app in a folder of its own, with a dependency given as a path, and the real tasks run in it.

  It has a runtime and a view with state, and a display that keeps what it is given instead of opening a
  window. Its dependencies are those of this repository, compiled already, so that nothing is fetched.
  """

  import ExUnit.Callbacks

  alias HobDev.Push.Manifest

  @hob_dev File.cwd!()
  @wait 60_000

  @window """
  defmodule Notes.Window do
    use Hob.View

    @impl true
    def render(assigns) do
      ~HOB\"""
      <div><text>{NotesUi.title(assigns.count)}</text></div>
      \"""
    end

    @impl true
    def handle_info(:add, assigns), do: {:noreply, %{assigns | count: assigns.count + 1}}
  end
  """

  @app """
  defmodule Notes.Application do
    use Application

    @impl true
    def start(_type, _args) do
      display = [display: Hob.Test.Display, display_opts: [name: Notes.Display]]
      children = [{Notes.App, [name: Notes.Runtime] ++ display}, Notes.Asked]
      Supervisor.start_link(children, strategy: :one_for_one)
    end
  end

  defmodule Notes.App do
    use Hob.Application

    @impl true
    def mount(_args), do: {:ok, [window("main", "Notes", do: root(Notes.Window, count: 0))]}
  end

  defmodule Notes.Asked do
    # Evaluates what a test writes into the file `ask`, as nothing else reaches this VM.
    use Task

    def start_link(_options), do: Task.start_link(&loop/0)

    defp loop do
      with :ok <- File.rename("ask", "asked") do
        {value, _binding} = Code.eval_string(File.read!("asked"))
        File.write!("answer.new", :erlang.term_to_binary(value))
        File.rename!("answer.new", "answer")
      end

      Process.sleep(10)
      loop()
    end
  end
  """

  @ui """
  defmodule NotesUi do
    def title(count), do: "Notes: \#{count}"
  end

  defprotocol NotesUi.Show do
    @fallback_to_any true
    def show(thing)
  end

  defimpl NotesUi.Show, for: Any do
    def show(_thing), do: "something"
  end

  defmodule NotesUi.Native do
    def version, do: 1
    def load, do: :erlang.load_nif(~c"/nonexistent", 0)
  end
  """

  @doc "Makes the project and compiles it. `checkout/3` copies it."
  def make(dir) do
    root = Path.join(dir, "notes")
    lib = Path.join(root, "_build/dev/lib")
    File.mkdir_p!(lib)

    # In :dev they are compiled as here. hob_dev isn't: it has its test support here.
    {:ok, apps} = Manifest.needed(Mix.Project.build_path(), :hob_dev)

    for app <- apps -- [:hob_dev] do
      from = Path.join([Mix.Project.build_path(), "lib", "#{app}"])
      {_output, 0} = System.cmd("cp", ["-a", from, lib])
    end

    write(root, "mix.exs", mix_exs())
    File.cp!(Path.join(@hob_dev, "mix.lock"), Path.join(root, "mix.lock"))
    write(root, "lib/notes.ex", @app)
    write(root, "lib/notes/window.ex", @window)
    write(root, "../notes_ui/mix.exs", ui_mix_exs())
    write(root, "../notes_ui/lib/notes_ui.ex", @ui)
    app = %{root: root, home: Path.join(dir, "home")}
    {_output, 0} = mix(app, ["compile"])
    app
  end

  @doc "Another machine: a copy of the project in another folder, compiled there, and a home of its own."
  def checkout(app, dir) do
    root = Path.join(dir, "notes")
    File.mkdir_p!(dir)
    from = Path.dirname(app.root)

    {_output, 0} =
      System.cmd("cp", ["-a", Path.join(from, "notes"), Path.join(from, "notes_ui"), dir])

    for name <- ["notes", "notes_ui"], do: File.rm_rf!(Path.join([root, "_build/dev/lib", name]))
    app = %{root: root, home: Path.join(dir, "home")}
    {_output, 0} = mix(app, ["compile"])
    app
  end

  def write(root, path, text) do
    path = Path.expand(path, root)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  @doc "Replaces text in a file of the project. The size has to change: Mix may miss it within a second."
  def edit(app, path, from, to) do
    path = Path.expand(path, app.root)
    text = File.read!(path)
    changed = String.replace(text, from, to)
    true = byte_size(changed) != byte_size(text)
    File.write!(path, changed)
  end

  @doc "Runs a Mix task in the project to its end. Returns what it said and its exit status."
  def mix(app, args, more_env \\ []) do
    File.mkdir_p!(app.home)

    # A question from Mix would wait for an answer for ever, and ExUnit has no time limit for `setup_all`.
    without_input = ["-c", ~s(exec "$@" < /dev/null), "sh" | command(args)]

    System.cmd("sh", without_input,
      cd: app.root,
      env: env(app) ++ more_env,
      stderr_to_stdout: true
    )
  end

  @doc "The program and arguments that run a Mix task with the Elixir that runs this."
  def command(args) do
    bin = Path.expand("../../bin", Application.app_dir(:elixir))
    [Path.join(bin, "elixir"), Path.join(bin, "mix") | args]
  end

  def env(app) do
    xdg = for {"XDG_" <> _rest = name, _value} <- System.get_env(), do: {name, nil}
    tmp = Path.join(app.home, "tmp")
    File.mkdir_p!(tmp)
    # Hex is there, and in the user's home as a rule. Without it Mix asks whether to install it.
    archives = {"MIX_ARCHIVES", Mix.path_for(:archives)}
    [{"MIX_ENV", "dev"}, {"HOME", app.home}, {"TMPDIR", tmp}, archives | xdg]
  end

  @doc """
  Starts `mix hob.host` with `args` and waits until the app runs. It ends with the test, or with `stop/1`, and
  if this VM is killed: a shell waits for the end of its own input, and then ends it.
  """
  def host(app, args) do
    File.mkdir_p!(app.home)

    pid =
      start_supervised!(%{
        id: make_ref(),
        restart: :temporary,
        start: {Task, :start_link, [fn -> run_host(app, args) end]}
      })

    host = %{app: app, pid: pid}
    wait_for(host, "Press Ctrl-C twice")
    host
  end

  @guard """
  exec 3<&0
  "$@" 0</dev/null 3<&- &
  app=$!
  (cat <&3 >/dev/null; kill -KILL $app) &
  wait $app
  """

  defp run_host(app, args) do
    env =
      for {name, value} <- env(app),
          do: {String.to_charlist(name), if(value, do: String.to_charlist(value), else: false)}

    port =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-c", @guard, "sh" | command(["hob.host" | args])],
        cd: app.root,
        env: env
      ])

    collect(port, "", nil)
  end

  defp collect(port, output, status) do
    receive do
      {^port, {:data, data}} ->
        collect(port, output <> data, status)

      {^port, {:exit_status, status}} ->
        collect(port, output, status)

      {:said, from} ->
        send(from, {self(), output, status})
        collect(port, output, status)
    end
  end

  def stop(host) do
    ref = Process.monitor(host.pid)
    Process.unlink(host.pid)
    Process.exit(host.pid, :kill)
    receive do: ({:DOWN, ^ref, :process, _pid, _reason} -> :ok)
  end

  @doc "What the host's terminal shows."
  def said(host), do: elem(ask_output(host), 0)

  defp ask_output(%{pid: pid}) do
    send(pid, {:said, self()})
    receive do: ({^pid, output, status} -> {output, status})
  end

  def wait_for(host, text, waited \\ 0) do
    {output, status} = ask_output(host)

    cond do
      output =~ text ->
        :ok

      status != nil or waited > @wait ->
        raise "the host didn't say #{inspect(text)} (exit status #{inspect(status)}):\n#{output}"

      true ->
        Process.sleep(20)
        wait_for(host, text, waited + 20)
    end
  end

  @doc "What `code` returns in the app's VM."
  def eval(%{app: app} = host, code, waited \\ 0) do
    answer = Path.join(app.root, "answer")

    if waited == 0 do
      File.rm(answer)
      File.write!(Path.join(app.root, "ask.new"), code)
      File.rename!(Path.join(app.root, "ask.new"), Path.join(app.root, "ask"))
    end

    case File.read(answer) do
      {:ok, term} ->
        :erlang.binary_to_term(term)

      {:error, :enoent} when waited < @wait ->
        Process.sleep(20)
        eval(host, code, waited + 20)

      {:error, :enoent} ->
        raise "the app doesn't answer:\n#{said(host)}"
    end
  end

  @doc """
  Waits until the app's window shows `text`: what its display was given last. The runtime isn't asked, because
  it draws anew for whoever asks.
  """
  def wait_until_shown(host, text, tries \\ 200) do
    shown =
      eval(host, """
      snapshot = Hob.Test.Display.latest_snapshot(Notes.Display)
      text = inspect(snapshot, structs: false, limit: :infinity, printable_limit: :infinity)
      [shown] = Regex.run(~r/(Notes|Counted|Total): \\d+/, text, capture: :first)
      shown
      """)

    cond do
      shown == text ->
        :ok

      tries == 0 ->
        raise "the window shows #{inspect(shown)}, not #{inspect(text)}:\n#{said(host)}"

      true ->
        Process.sleep(20)
        wait_until_shown(host, text, tries - 1)
    end
  end

  @doc "The line the host shows for the other machine, as arguments of Mix."
  def pair_line(host) do
    [line] = Regex.run(~r/mix (hob\.pair .*)/, said(host), capture: :all_but_first)
    String.split(line)
  end

  @doc "A port nobody uses now."
  def free_port do
    {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listener)
    :gen_tcp.close(listener)
    port
  end

  defp mix_exs do
    # From Hex, or from HOB_CHECKOUT.
    hob =
      case List.keyfind(Mix.Project.config()[:deps], :hob, 0) do
        {:hob, [path: path]} -> {:hob, path: path, override: true}
        from_hex -> from_hex
      end

    """
    defmodule Notes.MixProject do
      use Mix.Project

      def project do
        [
          app: :notes,
          version: "0.1.0",
          deps: deps(),
          deps_path: #{inspect(Path.expand(Mix.Project.deps_path()))}
        ]
      end

      def application, do: [mod: {Notes.Application, []}, extra_applications: [:logger]]

      defp deps do
        [
          #{inspect(hob)},
          {:notes_ui, path: "../notes_ui"},
          {:hob_dev, path: #{inspect(@hob_dev)}, only: :dev, runtime: false}
        ]
      end
    end
    """
  end

  defp ui_mix_exs do
    """
    defmodule NotesUi.MixProject do
      use Mix.Project
      def project, do: [app: :notes_ui, version: "0.1.0"]
    end
    """
  end
end
