defmodule HobDev.Push.PrivateFileTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias HobDev.Push.PrivateFile
  alias HobDev.TestSupport.Files

  @no_modes match?({:win32, _name}, :os.type()) && "Windows has no modes"

  setup do
    %{dir: Files.temp_dir()}
  end

  test "makes a missing directory and the file", %{dir: dir} do
    path = Path.join([dir, "new", "key"])

    assert PrivateFile.write(path, "secret") == :ok
    assert File.read!(path) == "secret"
  end

  @tag skip: @no_modes
  test "what it makes is for the owner alone", %{dir: dir} do
    path = Path.join([dir, "new", "key"])

    assert PrivateFile.write(path, "secret") == :ok
    assert Files.mode(path) == 0o600
    assert Files.mode(Path.dirname(path)) == 0o700
  end

  @tag skip: @no_modes
  test "leaves the mode of a directory that was there", %{dir: dir} do
    File.chmod!(dir, 0o755)
    assert PrivateFile.write(Path.join(dir, "key"), "secret") == :ok
    assert Files.mode(dir) == 0o755
  end

  test "write replaces a file, create doesn't, and neither leaves anything behind", %{dir: dir} do
    path = Path.join(dir, "key")

    assert PrivateFile.create(path, "first") == :ok
    assert PrivateFile.create(path, "second") == {:error, :eexist}
    assert File.read!(path) == "first"

    assert PrivateFile.write(path, "third") == :ok
    assert File.read!(path) == "third"
    assert File.ls!(dir) == ["key"]
  end

  test "a write that fails leaves the old file", %{dir: dir} do
    path = Path.join(dir, "key")
    :ok = PrivateFile.write(path, "old")

    assert Files.while_unwritable(dir, fn -> PrivateFile.write(path, "new") end) ==
             {:error, :eacces}

    assert File.read!(path) == "old"
  end

  # Looks as another user could, all through a write long enough to be caught in the middle of.
  @tag skip: @no_modes
  test "nobody else can open the file while it is being written", %{dir: dir} do
    File.chmod!(dir, 0o755)
    writer = Task.async(fn -> PrivateFile.write(Path.join(dir, "key"), large()) end)

    assert watch(dir, writer.pid, []) == []
    assert Task.await(writer) == :ok
  end

  defp large, do: :binary.copy(<<0>>, 64 * 1024 * 1024)

  defp watch(dir, writer, seen) do
    seen = Enum.filter(Path.wildcard(dir <> "/**", match_dot: true), &open?(&1, dir)) ++ seen
    if Process.alive?(writer), do: watch(dir, writer, seen), else: Enum.uniq(seen)
  end

  # The file's mode first: a directory is closed before anything is put in it, never after.
  defp open?(path, dir) do
    with {:ok, %{type: :regular, mode: mode}} when (mode &&& 0o077) != 0 <- File.stat(path),
         parent when parent != dir <- Path.dirname(path),
         {:ok, %{mode: mode}} when (mode &&& 0o077) == 0 <- File.stat(parent) do
      false
    else
      {:ok, %{mode: mode}} -> (mode &&& 0o077) != 0 and File.regular?(path)
      {:error, :enoent} -> false
      ^dir -> true
    end
  end
end
