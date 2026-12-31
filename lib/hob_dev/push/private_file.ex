defmodule HobDev.Push.PrivateFile do
  @moduledoc """
  Writes files only their owner can read: a machine's key, the list of keys it trusts, and the
  development server's token.

  The BEAM can't create a file with a mode, and a `chmod` after writing leaves a moment in which
  others can open it. So the file is written inside a new directory that is already closed to
  others, and only then moved into place. A reader finds the whole file or none of it.

  Windows ignores these modes. A file there takes the access list of the directory it is in.
  """

  @doc "Writes `data` to `path`, replacing what was there."
  @spec write(Path.t(), iodata()) :: :ok | {:error, File.posix()}
  def write(path, data), do: publish(path, data, &File.rename/2)

  @doc "Writes `data` to `path`, or returns `{:error, :eexist}` if something is there."
  @spec create(Path.t(), iodata()) :: :ok | {:error, File.posix()}
  def create(path, data), do: publish(path, data, &File.ln/2)

  defp publish(path, data, move) do
    dir = Path.dirname(path)
    random = Base.url_encode64(:crypto.strong_rand_bytes(12))
    staging = Path.join(dir, ".#{Path.basename(path)}.#{random}")
    new = Path.join(staging, "new")

    with :ok <- make_dir(dir),
         :ok <- File.mkdir(staging) do
      result =
        with :ok <- File.chmod(staging, 0o700),
             :ok <- File.write(new, data, [:exclusive, :sync]),
             :ok <- File.chmod(new, 0o600),
             do: move.(new, path)

      File.rm_rf(staging)
      result
    end
  end

  @doc """
  Makes a directory for its owner alone. One that is there keeps its mode, as others may have to enter
  it.
  """
  @spec make_dir(Path.t()) :: :ok | {:error, File.posix()}
  def make_dir(dir) do
    if File.dir?(dir) do
      :ok
    else
      with :ok <- File.mkdir_p(dir), do: File.chmod(dir, 0o700)
    end
  end

  @doc "Makes a directory if it isn't there, and refuses one that others can write to."
  @spec prepare_dir(Path.t()) :: :ok | {:error, {:open_to_others | File.posix(), Path.t()}}
  def prepare_dir(dir) do
    case make_dir(dir) do
      :ok -> check_unwritable(dir)
      {:error, reason} -> {:error, {reason, dir}}
    end
  end

  @doc """
  Refuses a directory that others can write to, as they could put files of their own in it.

  The directories it is in, up to the root, are refused if everyone can write to them: anyone could put
  another directory in its place. The sticky bit, as `/tmp` has it, prevents that. That a group can write
  to them is no reason, because many systems make every directory so, for a group of one. Such a group,
  the owners, and where links in the path lead aren't checked.
  """
  @spec check_unwritable(Path.t()) :: :ok | {:error, {:open_to_others | File.posix(), Path.t()}}
  def check_unwritable(path) do
    path = Path.expand(path)
    with :ok <- check(path, 0o022), do: check_above(path)
  end

  defp check_above(path) do
    case Path.dirname(path) do
      ^path -> :ok
      parent -> with :ok <- check(parent, 0o002, 0o1000), do: check_above(parent)
    end
  end

  @doc "Refuses a file that others can read or write."
  @spec check_private(Path.t()) :: :ok | {:error, {:open_to_others | File.posix(), Path.t()}}
  def check_private(path), do: check(path, 0o077)

  defp check(path, forbidden, unless \\ 0) do
    case File.stat(path) do
      {:ok, %{mode: mode}} ->
        open? = Bitwise.band(mode, forbidden) != 0 and Bitwise.band(mode, unless) == 0

        if open? and :os.type() != {:win32, :nt},
          do: {:error, {:open_to_others, path}},
          else: :ok

      {:error, reason} ->
        {:error, {reason, path}}
    end
  end
end
