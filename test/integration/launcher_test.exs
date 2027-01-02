defmodule Hob.DevServer.LauncherTest do
  use Hob.TestSupport.DevServer.Case, async: false

  alias Hob.DevServer.{Apps, Launcher, Tools}
  alias Hob.Inspector.Client
  alias HobDev.TestSupport.Target

  @fake_app Path.expand("../support/fake_app.exs", __DIR__)
  @windows match?({:win32, _}, :os.type())

  setup do
    Phoenix.PubSub.subscribe(Hob.DevServer.PubSub, "apps")
    :ok
  end

  # The launched process's output arrives asynchronously; each chunk is announced.
  defp await_line(handle, line, since \\ 0) do
    {:ok, %{lines: lines}} = Launcher.output(handle, since, 10_000)

    unless line in lines do
      assert_receive {:app, _what, ^handle}, 10_000
      await_line(handle, line, since)
    end
  end

  defp pgid(os_pid) do
    {out, 0} = System.cmd("ps", ["-o", "pgid=", "-p", to_string(os_pid)])
    String.trim(out)
  end

  # What the script printed after `name`.
  defp await_pid(launcher, handle, name, tries \\ 200) do
    {:ok, %{lines: lines}} = launcher.(:output, [handle])

    case Enum.find_value(lines, &Regex.run(~r/^#{name} (\d+)$/, &1)) do
      [_line, pid] ->
        pid

      nil when tries > 0 ->
        Process.sleep(50)
        await_pid(launcher, handle, name, tries - 1)
    end
  end

  defp alive?(os_pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", to_string(os_pid)], stderr_to_stdout: true))

  defp gone_within?(os_pid, ms) do
    cond do
      not alive?(os_pid) -> true
      ms <= 0 -> false
      true -> then(Process.sleep(50), fn :ok -> gone_within?(os_pid, ms - 50) end)
    end
  end

  defp in_group(pgid) do
    {out, 0} = System.cmd("ps", ["-axo", "pgid=,pid="])
    for line <- String.split(out, "\n", trim: true), [^pgid, pid] <- [String.split(line)], do: pid
  end

  # What stays when it is asked to end, and notes that it was.
  defp stubborn(asked),
    do: ~s(trap 'echo TERM > "#{asked}"' TERM; echo "me $$"; while :; do sleep 0.1; done)

  # As `xvfb-run` starts what it is given: not in its own place, and it doesn't pass signals on.
  defp script(child), do: ["sh", "-c", ~s((#{child}\) & echo "child $!"; echo "me $$"; wait)]

  defp launch!(spec) do
    assert {:ok, info} = Launcher.launch(Map.put_new(spec, "timeout", 30_000))
    on_exit(fn -> File.rm(info.endpoint_file) end)
    info
  end

  test "launches an app with inspection on, drives it, and stops it" do
    info = launch!(%{"command" => "elixir #{@fake_app}", "name" => "fake"})

    assert info.handle == "fake"
    assert info.status == :running
    assert info.app == "FakeLaunchedApp"

    assert {:ok, endpoint} = Apps.endpoint("fake")
    assert {:ok, %{"hello" => "there"}} = Client.request(endpoint, "echo", %{"hello" => "there"})
    assert Enum.any?(Apps.list(), &(&1.handle == "fake" and &1.launched))

    await_line("fake", "fake app ready")

    assert {:ok, %{status: :stopped}} = Launcher.stop("fake")
    assert {:ok, %{lines: lines}} = Launcher.output("fake")
    assert "fake app stopping" in lines
    refute File.exists?(info.endpoint_file)
    assert {:error, message} = Apps.endpoint("fake")
    assert message =~ "stopped"
  end

  # A `kill` that records what it is asked and refuses what could reach beyond the app it
  # was meant for: a negative operand before `--` (Ubuntu 24.04's procps 4.0.4 reads
  # `-TERM -1443247` as kill(-1), every process the user owns: on CI the runner itself),
  # or this VM's own group.
  defp recording_kill(dir) do
    log = Path.join(dir, "kill.log")
    shim = Path.join(dir, "kill")

    File.write!(shim, """
    #!/bin/sh
    log="${0%/*}/kill.log"
    printf '%s\\n' "$*" >> "$log"
    after=
    for arg in "$@"; do
      case "$arg" in
        --) after=1 ;;
        -#{pgid(System.pid())}) echo refused >> "$log"; exit 1 ;;
        -[0-9]*) [ -n "$after" ] || { echo refused >> "$log"; exit 1; } ;;
      esac
    done
    exec #{System.find_executable("kill")} "$@"
    """)

    File.chmod!(shim, 0o755)
    {dir, log}
  end

  defp calls(log) do
    case File.read(log) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  # Puts `recording_kill/1` first on this VM's PATH for the rest of the test; its log.
  defp record_kills_in_this_vm(dir) do
    {bin, log} = recording_kill(dir)
    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    on_exit(fn -> System.put_env("PATH", path) end)
    log
  end

  # A signal an app sends to its process group (or that its group gets) must not reach the
  # server: launched apps run in their own session, and the app signals only that group.
  # Were either not so, this SIGTERM would stop the test VM itself (on CI, the runner too).
  @tag :tmp_dir
  @tag skip: match?({:win32, _}, :os.type()) && "process groups are Unix-only"
  test "stopping an app never signals the server, even when the app signals its own group",
       %{tmp_dir: tmp} do
    {bin, log} = recording_kill(tmp)

    info =
      launch!(%{
        "command" => "elixir #{@fake_app}",
        "name" => "group",
        "env" => %{
          "FAKE_APP_SIGNAL_GROUP" => "1",
          "PATH" => bin <> ":" <> System.get_env("PATH")
        }
      })

    app_group = pgid(info.os_pid)
    refute app_group == pgid(System.pid())
    assert {:ok, %{status: :stopped}} = Launcher.stop("group")
    assert {:ok, %{lines: lines}} = Launcher.output("group")
    assert "fake app stopping" in lines
    assert calls(log) == ["-s TERM -- -#{app_group}"]
  end

  @tag :tmp_dir
  @tag skip: @windows && "a killed server leaves its apps running on Windows"
  test "a server that is killed takes its apps with it, also one that ignores SIGTERM",
       %{tmp_dir: tmp} do
    vm = Target.start_vm()
    :ok = Target.call(vm, :code, :add_pathsa, [:code.get_path()])
    {:ok, _started} = Target.call(vm, Application, :ensure_all_started, [:phoenix_pubsub])

    # Under a supervisor that is there, as a link to the process of this call would end them.
    for child <- [{Phoenix.PubSub, name: Hob.DevServer.PubSub}, Launcher] do
      child = Supervisor.child_spec(child, [])
      {:ok, _pid} = Target.call(vm, Supervisor, :start_child, [:kernel_safe_sup, child])
    end

    remote = &Target.call(vm, Launcher, &1, &2)

    {:ok, app} = remote.(:launch, [%{"command" => "elixir #{@fake_app}", "name" => "app"}])
    on_exit(fn -> File.rm(app.endpoint_file) end)
    asked = for name <- ["stubborn", "script"], do: Path.join(tmp, name)
    [alone, below] = Enum.map(asked, &stubborn/1)

    for {name, command} <- [{"stubborn", ["sh", "-c", alone]}, {"script", script(below)}] do
      spec = %{"command" => command, "name" => name, "timeout" => 0}
      {:ok, %{status: :starting}} = remote.(:launch, [spec])
    end

    pids =
      [app.os_pid, await_pid(remote, "stubborn", "me")] ++
        for name <- ["me", "child"], do: await_pid(remote, "script", name)

    assert Enum.all?(pids, &alive?/1)
    server = Target.call(vm, System, :pid, [])
    {_out, 0} = System.cmd("kill", ["-s", "KILL", "--", server])

    assert Enum.reject(pids, &gone_within?(&1, 10_000)) == []
    assert Enum.map(asked, &File.read!/1) == ["TERM\n", "TERM\n"]
  end

  @tag skip: @windows && "no sh on Windows"
  test "an app ends with the launcher, and so does what a script started for it" do
    spec = %{"command" => script("sleep 300"), "name" => "script", "timeout" => 0}
    {:ok, _info} = Launcher.launch(spec)
    pids = for name <- ["me", "child"], do: await_pid(&apply(Launcher, &1, &2), "script", name)
    assert Enum.all?(pids, &alive?/1)

    stop_supervised!(Launcher)
    assert Enum.reject(pids, &gone_within?(&1, 10_000)) == []
  end

  @tag skip: @windows && "no sh on Windows"
  test "an app that ends by itself leaves what it started alone, and nothing of the launcher's" do
    script = ~S(sleep 300 >/dev/null 2>&1 & echo "child $!"; echo "me $$"; exit 3)

    {:error, _exited} =
      Launcher.launch(%{"command" => ["sh", "-c", script], "name" => "background"})

    [me, child] =
      for name <- ["me", "child"],
          do: await_pid(&apply(Launcher, &1, &2), "background", name)

    # Its pid is the one the launcher knows.
    assert {:ok, %{exit_status: 3, os_pid: os_pid}} = Launcher.info("background")
    assert to_string(os_pid) == me

    # The shell that waited for the launcher's end has gone by now, and would have asked it to end.
    assert Enum.find(1..100, fn _try -> in_group(me) == [child] || Process.sleep(50) == :never end)

    {_out, 0} = System.cmd("kill", ["-s", "KILL", "--", child])
  end

  test "an app doesn't get the server's token, unless it is launched with one" do
    names = ["HOB_DEV_TOKEN", "HOB_DEV_SERVER_FILE"]
    before = Map.new(names, &{&1, System.get_env(&1)})
    on_exit(fn -> System.put_env(before) end)
    System.put_env(Map.new(names, &{&1, "the server's"}))

    seen = fn handle ->
      {:ok, endpoint} = Apps.endpoint(handle)

      for name <- names do
        {:ok, %{"value" => value}} = Client.request(endpoint, "getenv", %{"name" => name})
        value
      end
    end

    launch!(%{"command" => "elixir #{@fake_app}", "name" => "plain"})
    assert seen.("plain") == [nil, nil]
    Launcher.stop("plain")

    env = %{"HOB_DEV_TOKEN" => "its own"}
    launch!(%{"command" => "elixir #{@fake_app}", "name" => "given", "env" => env})
    assert seen.("given") == ["its own", nil]
    Launcher.stop("given")
  end

  test "a line that never ends is kept in pieces, and what isn't UTF-8 is still sent" do
    print = ~S'''
    :io.setopts(:standard_io, encoding: :latin1)
    IO.binwrite(["caf", 0xE9, "\n", String.duplicate("q", 40_000)])
    Process.sleep(:infinity)
    '''

    spec = %{"command" => ["elixir", "-e", print], "name" => "endless", "timeout" => 0}
    {:ok, _starting} = Launcher.launch(spec)
    await_line("endless", String.duplicate("q", 16_384))
    await_line("endless", "caf\uFFFD")

    assert {:ok, [%{"text" => text}]} = Tools.call("output", %{"app" => "endless"})
    assert "caf\uFFFD" in JSON.decode!(text)["lines"]
    Launcher.stop("endless")
  end

  @print %{
    "command" => ["elixir", "-e", ~S|IO.puts("got " <> System.get_env("PW")); System.halt(1)|],
    "env" => %{"PW" => "hunter2"},
    "timeout" => 30_000
  }

  test "an app keeps the secrets it was launched with when it is started again" do
    spec = Map.put(@print, "name", "secretive")
    assert {:error, message} = Launcher.launch(spec, ["hunter2"])
    assert message =~ "got [masked]"

    assert {:error, message} = Launcher.restart("secretive", 30_000)
    assert [_before, _first, _again] = String.split(message, "got [masked]")
    refute message =~ "hunter2"
  end

  test "neither an app's secrets nor its output are in what is said of its process" do
    {:error, _exited} = Launcher.launch(Map.put(@print, "name", "quiet"), ["hunter2"])
    {:error, _exited} = Launcher.launch(Map.put(@print, "name", "silent"), ["other-secret"])

    [quiet, silent] =
      for name <- ["quiet", "silent"] do
        [{pid, _value}] = Registry.lookup(Hob.DevServer.Launcher.Registry, name)
        pid
      end

    # As a map, with every field.
    everything = silent |> :sys.get_state() |> Map.from_struct() |> inspect(limit: :infinity)
    assert everything =~ "got hunter2"
    refute everything =~ "other-secret"
    refute inspect(:sys.get_state(silent).run, limit: :infinity) =~ "hunter2"
    refute inspect(:sys.get_status(quiet), limit: :infinity) =~ "hunter2"

    # A call it doesn't know ends it, with its state as an argument in the stack trace.
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {{:function_clause, _stacktrace}, _call} =
                 catch_exit(GenServer.call(quiet, :unknown))

        refute Process.alive?(quiet)
        Logger.flush()
      end)

    assert log =~ "terminating"
    refute log =~ "hunter2"
  end

  test "the environment an app can't be started with isn't in the error, nor in a log" do
    for value <- ["hunter2\0", "hunter2" <> <<255>>] do
      spec = %{@print | "env" => %{"PW" => value}}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, message} = Launcher.launch(spec)
          assert message =~ ~r/\Acan't start elixir with this environment/
          refute message =~ "hunter2"
          Logger.flush()
        end)

      refute log =~ "hunter2"
    end
  end

  test "the last line of an app that hangs is shown, also if it hasn't ended" do
    hangs = ["elixir", "-e", ~S|IO.write("waiting for hunter2"); Process.sleep(:infinity)|]
    spec = %{"command" => hangs, "name" => "hangs", "timeout" => 0}
    {:ok, _starting} = Launcher.launch(spec, ["hunter2"])

    assert Enum.find(1..200, fn _try ->
             Launcher.tail("hangs", 5) == {:ok, ["waiting for [masked]"]} ||
               Process.sleep(50) == :never
           end)

    Launcher.stop("hangs")
  end

  test "host tools act on the most recent live app when no app is given" do
    assert {:error, "no app has been launched" <> _} = Tools.call("output", %{})

    launch!(%{"command" => "elixir #{@fake_app}", "name" => "older"})
    launch!(%{"command" => "elixir #{@fake_app}", "name" => "newer"})
    await_line("newer", "fake app ready")

    assert {:ok, [%{"text" => text}]} = Tools.call("stop", %{})
    assert %{"handle" => "newer", "status" => "stopped"} = JSON.decode!(text)

    # The newest one stopped, so the default is the newest app still running.
    assert {:ok, [%{"text" => text}]} = Tools.call("stop", %{})
    assert %{"handle" => "older", "status" => "stopped"} = JSON.decode!(text)

    # Nothing runs any more: the default is the newest app, whatever its state.
    assert {:ok, [%{"text" => text}]} = Tools.call("output", %{})
    assert "fake app ready" in JSON.decode!(text)["lines"]
    assert {:ok, %{lines: lines}} = Launcher.output("newer")
    assert JSON.decode!(text)["lines"] == lines
  end

  test "restart runs the same command again" do
    launch!(%{"command" => "elixir #{@fake_app}", "name" => "again"})
    {:ok, %{next: mark}} = Launcher.output("again")

    assert {:ok, %{status: :running}} = Launcher.restart("again", 30_000)
    await_line("again", "fake app booting", mark)
    assert {:ok, %{lines: lines}} = Launcher.output("again", mark)
    assert Enum.any?(lines, &(&1 =~ "restarting"))

    Launcher.stop("again")
  end

  test "headless runs the app with HOB_HEADLESS=1, and restart keeps it" do
    launch!(%{"command" => "elixir #{@fake_app}", "name" => "hidden", "headless" => true})
    assert {:ok, endpoint} = Apps.endpoint("hidden")

    assert {:ok, %{"value" => "1"}} =
             Client.request(endpoint, "getenv", %{"name" => "HOB_HEADLESS"})

    assert {:ok, %{status: :running}} = Launcher.restart("hidden", 30_000)
    assert {:ok, endpoint} = Apps.endpoint("hidden")

    assert {:ok, %{"value" => "1"}} =
             Client.request(endpoint, "getenv", %{"name" => "HOB_HEADLESS"})

    Launcher.stop("hidden")

    launch!(%{"command" => "elixir #{@fake_app}", "name" => "shown"})
    assert {:ok, endpoint} = Apps.endpoint("shown")

    assert {:ok, %{"value" => nil}} =
             Client.request(endpoint, "getenv", %{"name" => "HOB_HEADLESS"})

    Launcher.stop("shown")

    assert {:error, "headless must be true or false"} =
             Launcher.launch(%{"command" => "elixir #{@fake_app}", "headless" => "yes"})
  end

  test "default handles count up" do
    a = launch!(%{"command" => "elixir #{@fake_app}"})
    b = launch!(%{"command" => "elixir #{@fake_app}"})
    assert a.handle != b.handle
    assert a.handle =~ ~r/^app-\d+$/
    Launcher.stop(a.handle)
    Launcher.stop(b.handle)
  end

  # With many others in the queue, the launcher asks for the number of a process that has ended.
  test "an app that is gone at once is reported as that, also on a busy machine" do
    launch!(%{"command" => "elixir #{@fake_app}", "name" => "copy"})
    busy = for _nth <- 1..300, do: spawn(fn -> Enum.reduce(Stream.cycle([1]), 0, &(&1 + &2)) end)
    on_exit(fn -> for pid <- busy, do: Process.exit(pid, :kill) end)

    for nth <- 1..5 do
      assert {:error, message} =
               Launcher.launch(%{"command" => ["sh", "-c", "exit 3"], "name" => "gone-#{nth}"})

      assert message =~ "exited with status 3"

      # This one is taken for a second copy. If its number isn't known, no gap is left for it.
      second = %{"command" => ["sh", "-c", "exit 0"], "name" => "second-#{nth}"}
      assert {:error, message} = Launcher.launch(second)
      assert message =~ ~r/the launched process( \d+)? exited;/
    end
  end

  test "an app that exits before it can be driven reports its output" do
    command = ["elixir", "-e", "IO.puts(\"boom: missing config\"); System.halt(3)"]

    assert {:error, message} = Launcher.launch(%{"command" => command, "timeout" => 30_000})
    assert message =~ "exited with status 3"
    assert message =~ "boom: missing config"
  end

  # An app that allows one instance hands off to the running copy and exits.
  test "a launch that exits while a copy of the app runs names that copy" do
    running = launch!(%{"command" => "elixir #{@fake_app}", "name" => "running-copy"})

    assert {:error, message} =
             Launcher.launch(%{
               "command" => ["elixir", "-e", "System.halt"],
               "name" => "handed-off",
               "timeout" => 30_000
             })

    assert message =~
             "endpoint #{running.endpoint_file} belongs to pid #{running.os_pid} " <>
               "(FakeLaunchedApp), which is still running"

    assert {:ok, %{handoff: %{os_pid: os_pid}}} = Launcher.info("handed-off")
    assert to_string(os_pid) == to_string(running.os_pid)
    assert {:error, reason} = Apps.endpoint("handed-off")
    assert reason =~ "belongs to pid #{running.os_pid}"
    Launcher.stop("running-copy")
  end

  test "a launch that crashes while a copy of the app runs is reported as a crash" do
    running = launch!(%{"command" => "elixir #{@fake_app}", "name" => "running-copy"})

    assert {:error, message} =
             Launcher.launch(%{
               "command" => ["elixir", "-e", "System.halt(3)"],
               "name" => "crashed",
               "timeout" => 30_000
             })

    assert message =~ "crashed exited with status 3"
    refute message =~ "belongs to pid #{running.os_pid}"
    assert {:ok, %{handoff: nil}} = Launcher.info("crashed")
    Launcher.stop("running-copy")
  end

  # Killed by pid, never as a group: an exited app's group id could already belong to an
  # unrelated group. On Unix the kills go through `recording_kill/1`.
  @tag :tmp_dir
  test "an app that never opens an endpoint is killed on stop, by its pid alone", %{
    tmp_dir: tmp
  } do
    command = ["elixir", "-e", "IO.puts(\"compiling\"); Process.sleep(:infinity)"]

    assert {:ok, %{status: :starting, handle: handle, os_pid: os_pid}} =
             Launcher.launch(%{"command" => command, "timeout" => 500})

    unix? = not match?({:win32, _}, :os.type())
    log = if unix?, do: record_kills_in_this_vm(tmp)

    assert {:ok, %{status: :stopped}} = Launcher.stop(handle)
    if unix?, do: assert(calls(log) == ["-s KILL -- #{os_pid}"])
  end

  test "output pages forward from a mark" do
    script = "for i <- 1..5, do: IO.puts(\"line \#{i}\"); Process.sleep(:infinity)"

    {:ok, %{handle: handle}} =
      Launcher.launch(%{"command" => ["elixir", "-e", script], "timeout" => 0})

    await_line(handle, "line 5")

    assert {:ok, %{lines: ["line 1", "line 2"], next: next}} = Launcher.output(handle, 0, 2)
    assert {:ok, %{lines: ["line 3", "line 4", "line 5"]}} = Launcher.output(handle, next, 10)
    Launcher.stop(handle)
  end

  test "bad launch specs are errors" do
    assert {:error, "command not found: no-such-hob-command"} =
             Launcher.launch(%{"command" => "no-such-hob-command"})

    assert {:error, "no such directory: " <> _} =
             Launcher.launch(%{"command" => "elixir", "cwd" => "/no/such/dir"})

    assert {:error, _} = Launcher.stop("never-launched")
  end
end
