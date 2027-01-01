defmodule HobDev.TestSupport.Files do
  @moduledoc false

  import ExUnit.Callbacks

  @doc "A new directory under TMPDIR, removed when the test is over."
  def temp_dir do
    random = Base.url_encode64(:crypto.strong_rand_bytes(9))
    dir = Path.join(System.tmp_dir!(), "hob-dev-#{random}")
    File.mkdir!(dir)
    # A host refuses a directory its group can write to, which some systems make by default.
    File.chmod!(dir, 0o755)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  @doc """
  Why a test that makes links is skipped, or `false` where they can be made. Windows lets
  administrators make them, and others only in its developer mode.
  """
  def no_links do
    random = Base.url_encode64(:crypto.strong_rand_bytes(9))
    link = Path.join(System.tmp_dir!(), "hob-dev-link-#{random}")

    with :ok <- File.ln_s(link <> "-target", link) do
      File.rm!(link)
      false
    else
      {:error, reason} -> "can't make links here: #{:file.format_error(reason)}"
    end
  end

  @doc """
  Makes a link at `path`, where a relative `target` counts from. On Windows, Erlang takes the folder it
  runs in for that, and makes every link absolute.
  """
  def link!(target, path) do
    target =
      if match?({:win32, _name}, :os.type()),
        do: Path.expand(target, Path.dirname(path)),
        else: target

    File.ln_s!(target, path)
  end

  @doc "Runs `fun` while nothing in `dir` can be made, replaced or deleted."
  def while_unwritable(dir, fun) do
    # Windows has no modes. There this denies it to everyone (S-1-1-0), administrators too.
    {deny, allow} =
      if match?({:win32, _name}, :os.type()),
        do: {["/deny", "*S-1-1-0:(OI)(CI)(WD,AD,DE,DC)"], ["/remove:d", "*S-1-1-0"]},
        else: {0o500, 0o700}

    permit!(dir, deny)

    try do
      fun.()
    after
      permit!(dir, allow)
    end
  end

  defp permit!(dir, mode) when is_integer(mode), do: File.chmod!(dir, mode)

  defp permit!(dir, arguments) do
    path = String.replace(dir, "/", "\\")
    {_output, 0} = System.cmd("icacls", [path | arguments], stderr_to_stdout: true)
  end

  def mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)
end
