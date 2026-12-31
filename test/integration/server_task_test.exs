defmodule Mix.Tasks.Hob.ServerTest do
  use ExUnit.Case, async: false

  alias HobDev.TestSupport.Files

  @moduletag :capture_log

  setup do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    before = System.get_env("HOB_DEV_TOKEN")

    on_exit(fn ->
      Mix.shell(shell)
      System.put_env(%{"HOB_DEV_TOKEN" => before})
    end)

    dir = Files.temp_dir()
    file = Path.join(dir, "token")
    File.write!(file, "from-a-file\n")
    File.chmod!(file, 0o600)
    %{dir: dir, token_file: file}
  end

  # The token of a server started with `args`, which is stopped again. The shell's messages come here.
  defp token(args, dir) do
    connection = Path.join(dir, "server.json")
    test = self()

    {server, ref} =
      spawn_monitor(fn ->
        Process.put(:"$callers", [test])
        Mix.Tasks.Hob.Server.run(["--port", "0", "--file", connection] ++ args)
      end)

    details = connection |> wait_for(ref) |> JSON.decode!()
    supervisor = Process.monitor(Hob.DevServer.Supervisor)
    Process.exit(server, :shutdown)
    assert_receive {:DOWN, ^supervisor, :process, _pid, _reason}, 5_000
    File.rm!(connection)
    details["token"]
  end

  # It is renamed into place, so it is there as a whole.
  defp wait_for(path, ref) do
    case File.read(path) do
      {:ok, content} ->
        content

      {:error, :enoent} ->
        refute_receive {:DOWN, ^ref, :process, _pid, _reason}, 50
        wait_for(path, ref)
    end
  end

  test "the token comes from a file, from the environment or from the arguments", context do
    %{dir: dir, token_file: file} = context
    System.put_env("HOB_DEV_TOKEN", "from-the-environment")

    assert token(["--token-file", file], dir) == "from-a-file"
    assert token([], dir) == "from-the-environment"
    assert token(["--token", "an-argument"], dir) == "an-argument"
    refute_received {:mix_shell, :error, _warning}

    System.put_env("HOB_DEV_TOKEN", "")
    assert byte_size(token([], dir)) > 40
  end

  @tag skip: match?({:win32, _}, :os.type()) && "Windows has no modes"
  test "a token file others can read is used, with a warning", %{dir: dir, token_file: file} do
    File.chmod!(file, 0o640)
    assert token(["--token-file", file], dir) == "from-a-file"
    assert_received {:mix_shell, :error, [warning]}
    assert warning =~ "chmod 600 '#{file}'"
  end

  test "a token file that is missing or has no token in it is an error", context do
    %{dir: dir, token_file: file} = context
    run = &Mix.Tasks.Hob.Server.run(["--token-file", &1 | &2])

    assert_raise Mix.Error, ~r/can't read .*: no such file/, fn ->
      run.(Path.join(dir, "none"), [])
    end

    assert_raise Mix.Error, ~r/give one of them/, fn -> run.(file, ["--token", "other"]) end

    for text <- ["", " \n", " spaces \n", "two words", "two\nlines", "caf\xE9"] do
      File.write!(file, text)
      error = assert_raise Mix.Error, fn -> run.(file, []) end
      assert error.message =~ "without spaces, and nothing else"
      refute error.message =~ "two words"
    end
  end
end
