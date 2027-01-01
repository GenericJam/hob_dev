defmodule Hob.DevServer.VisibleWindowE2ETest do
  # Asks Windows whether the window of a launched app is on the screen. The app can't tell: a
  # window that was hidden from its start looks open to it, and gives screenshots.
  use Hob.TestSupport.DevServer.Case, async: false

  alias Hob.DevServer.{Apps, Launcher}
  alias Hob.Inspector.Client
  alias Hob.TestSupport.HobCheckout

  @moduletag :e2e
  @moduletag :capture_log
  @moduletag :tmp_dir
  @moduletag timeout: 900_000
  @moduletag skip: not match?({:win32, _}, :os.type()) && "asks Windows about its windows"

  @console_title "hob_dev-window-test"

  # The launcher starts `mix` as `erl.exe`, and anything else as it is. A batch file has a console,
  # which must not show up beside the window.
  test "mix opens a window that is on the screen" do
    assert_only_its_window(HobCheckout.form_command())
  end

  # `tmp_dir` is named after the test, and cmd.exe ends a command at a comma.
  test "a batch file opens a window that is on the screen and no console", %{tmp_dir: tmp} do
    batch = Path.join(tmp, "app.bat")
    File.write!(batch, "@title #{@console_title}\r\n@call #{HobCheckout.form_command()}\r\n")
    assert_only_its_window(~s("#{batch}"))
  end

  test "a headless app opens nothing on the screen" do
    before = on_screen()

    with_app(HobCheckout.form_command(), true, fn endpoint ->
      assert opened_since(before, endpoint) == []
    end)
  end

  defp assert_only_its_window(command) do
    before = on_screen()

    with_app(command, false, fn endpoint ->
      assert {:ok, [%{"handle" => "0x" <> handle}]} =
               Client.request(endpoint, "windows", %{}, 60_000)

      assert opened_since(before, endpoint) == [String.to_integer(handle, 16)]

      # Reads wait until the window has drawn, which one that is hidden never does.
      assert {:ok, snapshot} = Client.request(endpoint, "aria_snapshot", %{}, 60_000)
      assert inspect(snapshot) =~ "Display name"
    end)
  end

  defp with_app(command, headless, fun) do
    assert {:ok, %{status: :running}} =
             Launcher.launch(%{
               "command" => command,
               "cwd" => HobCheckout.root!(),
               "env" => HobCheckout.env(),
               "name" => "form",
               "headless" => headless,
               "timeout" => 600_000
             })

    try do
      {:ok, endpoint} = Apps.endpoint("form")
      fun.(endpoint)
    after
      Launcher.stop("form")
    end
  end

  # The app's new windows and its console. What other programs open meanwhile doesn't count.
  defp opened_since(before, endpoint) do
    before = MapSet.new(before, & &1.handle)

    for window <- on_screen(),
        window.handle not in before,
        window.pid == to_string(endpoint["os_pid"]) or its_console?(window),
        do: window.handle
  end

  # A console may be a window of Windows Terminal, which the app didn't start: only the title tells.
  # It is the one the batch file gives it, or else the program's path.
  defp its_console?(window) do
    window.class in ~w(ConsoleWindowClass CASCADIA_HOSTING_WINDOW_CLASS) and
      window.title =~ ~r/#{@console_title}|\berl\.exe/i
  end

  @script """
  Add-Type @"
  using System; using System.Collections.Generic; using System.Runtime.InteropServices; using System.Text;
  public static class Screen {
    delegate bool Each(IntPtr window, IntPtr unused);
    public struct Rect { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] static extern bool EnumWindows(Each each, IntPtr unused);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr window, out Rect rect);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr window, StringBuilder name, int size);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr window, StringBuilder title, int size);
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr window, int what, out int value, int size);
    public static List<string> Windows() {
      var found = new List<string>();
      EnumWindows((window, unused) => {
        Rect rect; int cloaked; uint process; var name = new StringBuilder(256); var title = new StringBuilder(512);
        GetWindowRect(window, out rect);
        GetWindowThreadProcessId(window, out process);
        GetClassName(window, name, 256);
        GetWindowText(window, title, 512);
        DwmGetWindowAttribute(window, 14, out cloaked, 4);
        if (IsWindowVisible(window) && cloaked == 0 && rect.Right > rect.Left && rect.Bottom > rect.Top)
          found.Add((long)window + "\\t" + process + "\\t" + name + "\\t" + title.Replace('\\r', ' ').Replace('\\n', ' '));
        return true;
      }, IntPtr.Zero);
      return found;
    }
  }
  "@
  [Screen]::Windows()
  """

  # All windows the user can see.
  defp on_screen do
    {out, 0} = System.cmd("powershell", ["-NoProfile", "-Command", @script])

    for line <- String.split(out, ["\r\n", "\n"], trim: true) do
      [handle, pid, class, title] = String.split(line, "\t", parts: 4)
      %{handle: String.to_integer(handle), pid: pid, class: class, title: title}
    end
  end
end
