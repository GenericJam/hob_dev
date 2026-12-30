defmodule Hob.DevServer.CrashE2ETest do
  # A launched app that crashes in native code while a trace records: its output and
  # info say how it died, show the panic with its backtrace and the crash report file,
  # and the last step the trace kept.
  use ExUnit.Case, async: false

  alias Hob.DevServer.{Apps, Launcher, Tools, Traces}
  alias Hob.Inspector.Client
  alias Hob.TestSupport.HobCheckout

  @moduletag :e2e
  @moduletag :capture_log
  @moduletag timeout: 900_000

  setup do
    tmp = Path.join(System.tmp_dir!(), "hob-crash-e2e-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(tmp) end)

    start_supervised!({Phoenix.PubSub, name: Hob.DevServer.PubSub})
    start_supervised!(Traces)
    start_supervised!(Launcher)
    %{tmp: tmp}
  end

  # Runs the form as "crashing" with a trace recording, and makes it panic after one step.
  defp panic!(tmp) do
    crashes = Path.join(tmp, "crashes")
    trace = Path.join(tmp, "trace")

    assert {:ok, %{status: :running}} =
             Launcher.launch(%{
               "command" => HobCheckout.form_command(),
               "cwd" => HobCheckout.root!(),
               "env" => Map.put(HobCheckout.env(), "HOB_CRASH_DIR", crashes),
               "headless" => true,
               "name" => "crashing",
               "timeout" => 600_000
             })

    assert {:ok, [%{"text" => _}]} =
             Tools.call("trace_start", %{"app" => "crashing", "path" => trace})

    name = %{"role" => "textbox", "name" => "Display name"}

    assert {:ok, _} =
             Tools.call("fill", %{"app" => "crashing", "target" => name, "text" => "Ada"})

    # Crash it, outside the trace so the fill stays its last step, once eval has answered:
    # the crash thread aborts the process at once, which could otherwise beat the reply.
    Phoenix.PubSub.subscribe(Hob.DevServer.PubSub, "apps")
    {:ok, endpoint} = Apps.endpoint("crashing")
    panic = ~s[spawn(fn -> Process.sleep(200); Hob.Native.Backend.test_crash("panic") end)]

    assert {:ok, _} =
             Client.request(endpoint, "eval", %{"code" => panic}, 10_000, trace: false)

    await_exit("crashing")

    assert {:ok, %{status: :exited, lines: lines, crash: crash}} =
             Launcher.output("crashing", nil, 1_000)

    %{output: Enum.join(lines, "\n"), crash: crash, crashes: crashes, trace: trace}
  end

  test "a native panic: the exit, the panic with its backtrace and its report", %{tmp: tmp} do
    %{output: output, crash: crash, crashes: crashes} = panic!(tmp)

    assert output =~ "Hob panic in thread 'hob-test-crash'"
    assert output =~ "Hob test crash: a deliberate panic (test_crash)"
    assert output =~ "backtrace:"
    assert output =~ "--- crash: panic in thread 'hob-test-crash'"

    assert crash.summary =~ "panic in thread 'hob-test-crash'"
    assert crash.summary =~ "Hob test crash: a deliberate panic (test_crash)"
    assert [%{kind: "panic", backtrace: [_ | _]} | _] = crash.reports
    assert [_ | _] = crash.files
    assert Enum.all?(crash.files, &(String.starts_with?(&1, crashes) and File.regular?(&1)))

    unless match?({:win32, _}, :os.type()) do
      assert %{signal: "SIGABRT", exit: "signal SIGABRT (6)"} = crash
      assert Enum.any?(crash.reports, &(&1.kind == "signal" and &1.signal == "SIGABRT"))
    end
  end

  test "a native panic: the last step its trace kept, and the same from the host tools",
       %{tmp: tmp} do
    %{output: output, crash: crash, trace: trace} = panic!(tmp)

    assert %{dir: ^trace, last_step: %{cmd: "fill", ok: true}, index: index} = crash.trace
    assert File.read!(index) =~ "fill"
    assert output =~ "--- last trace step: #1 fill"

    # The host tools give the same.
    assert {:ok, [%{"text" => text}]} = Tools.call("output", %{"app" => "crashing"})
    assert %{"crash" => %{"summary" => summary}} = JSON.decode!(text)
    assert summary == crash.summary
    assert {:ok, %{status: :exited, crash: %{summary: ^summary}}} = Launcher.info("crashing")
  end

  if match?({:win32, _}, :os.type()), do: @tag(skip: "Windows has no signals to send")

  test "a fatal signal another process sent is reported as sent, not as the app's fault",
       %{tmp: tmp} do
    assert {:ok, %{status: :running}} =
             Launcher.launch(%{
               "command" => HobCheckout.form_command(),
               "cwd" => HobCheckout.root!(),
               "env" => Map.put(HobCheckout.env(), "HOB_CRASH_DIR", Path.join(tmp, "crashes")),
               "headless" => true,
               "name" => "killed",
               "timeout" => 600_000
             })

    assert {:ok, %{os_pid: os_pid}} = Launcher.info("killed")
    # macOS reports a SIGSEGV someone sent as a fault, with no sender; Linux says who.
    signal = if match?({:unix, :darwin}, :os.type()), do: "ABRT", else: "SEGV"

    Phoenix.PubSub.subscribe(Hob.DevServer.PubSub, "apps")
    {_output, 0} = System.cmd("kill", ["-#{signal}", to_string(os_pid)])
    await_exit("killed")

    assert {:ok, %{status: :exited, crash: crash}} = Launcher.output("killed", nil, 1_000)
    assert crash.exit =~ "SIG#{signal}"
    assert crash.summary =~ ~r/^signal SIG#{signal} sent by process \d+ .*not a crash/
    assert [%{kind: "signal", sent_by: sender} | _] = crash.reports
    assert sender != os_pid
  end

  test "a panic a NIF call recovers from is no crash: no report, and a clean exit after",
       %{tmp: tmp} do
    crashes = Path.join(tmp, "crashes")

    assert {:ok, %{status: :running}} =
             Launcher.launch(%{
               "command" => HobCheckout.form_command(),
               "cwd" => HobCheckout.root!(),
               "env" => Map.put(HobCheckout.env(), "HOB_CRASH_DIR", crashes),
               "headless" => true,
               "name" => "recovering",
               "timeout" => 600_000
             })

    {:ok, endpoint} = Apps.endpoint("recovering")
    code = ~s[try do Hob.Native.Backend.test_crash("caught") catch :error, reason -> reason end]

    assert {:ok, %{"result" => ":nif_panicked"}} =
             Client.request(endpoint, "eval", %{"code" => code})

    # The app goes on; then it stops by itself, cleanly.
    name = %{"role" => "textbox", "name" => "Display name"}

    assert {:ok, _} =
             Tools.call("fill", %{"app" => "recovering", "target" => name, "text" => "Ada"})

    Phoenix.PubSub.subscribe(Hob.DevServer.PubSub, "apps")
    Client.request(endpoint, "eval", %{"code" => "System.stop(0)"}, 10_000)
    await_exit("recovering")

    assert {:ok, %{status: :exited, exit_status: 0, crash: nil, lines: lines}} =
             Launcher.output("recovering", nil, 1_000)

    output = Enum.join(lines, "\n")
    assert output =~ "panicked at"
    assert output =~ "a panic its NIF call recovers from"
    refute output =~ "Hob panic"
    refute output =~ "--- crash"
    assert File.ls(crashes) in [{:error, :enoent}, {:ok, []}]
  end

  defp await_exit(handle) do
    case Launcher.info(handle) do
      {:ok, %{status: :exited}} ->
        :ok

      _running ->
        assert_receive {:app, :changed, ^handle}, 60_000
        await_exit(handle)
    end
  end
end
