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

  # The launcher starts `mix` as `erl.exe`, and anything else as it is. A batch file has a console,
  # which must not show up beside the window.
  test "mix opens a window that is on the screen" do
    assert_only_its_window(HobCheckout.form_command())
  end

  # `tmp_dir` is named after the test, and cmd.exe ends a command at a comma.
  test "a batch file opens a window that is on the screen and no console", %{tmp_dir: tmp} do
    batch = Path.join(tmp, "app.bat")
    File.write!(batch, "@call #{HobCheckout.form_command()}\r\n")
    assert_only_its_window(~s("#{batch}"))
  end

  test "a headless app opens nothing on the screen" do
    before = on_screen()

    with_app(HobCheckout.form_command(), true, fn _endpoint ->
      assert MapSet.difference(on_screen(), before) == MapSet.new()
    end)
  end

  defp assert_only_its_window(command) do
    before = on_screen()

    with_app(command, false, fn endpoint ->
      assert {:ok, [%{"handle" => "0x" <> handle}]} =
               Client.request(endpoint, "windows", %{}, 60_000)

      assert MapSet.difference(on_screen(), before) ==
               MapSet.new([String.to_integer(handle, 16)])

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

  @script """
  Add-Type @"
  using System; using System.Collections.Generic; using System.Runtime.InteropServices;
  public static class Screen {
    delegate bool Each(IntPtr window, IntPtr unused);
    public struct Rect { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] static extern bool EnumWindows(Each each, IntPtr unused);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr window, out Rect rect);
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr window, int what, out int value, int size);
    public static List<long> Windows() {
      var found = new List<long>();
      EnumWindows((window, unused) => {
        Rect rect; int cloaked;
        GetWindowRect(window, out rect);
        DwmGetWindowAttribute(window, 14, out cloaked, 4);
        if (IsWindowVisible(window) && cloaked == 0 && rect.Right > rect.Left && rect.Bottom > rect.Top)
          found.Add((long)window);
        return true;
      }, IntPtr.Zero);
      return found;
    }
  }
  "@
  [Screen]::Windows()
  """

  # The handles of all windows the user can see.
  defp on_screen do
    {out, 0} = System.cmd("powershell", ["-NoProfile", "-Command", @script])
    for line <- String.split(out), into: MapSet.new(), do: String.to_integer(line)
  end
end
