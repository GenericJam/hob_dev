defmodule HobDev.Push.PrivateFile do
  @moduledoc """
  Writes files only their owner can read: a machine's key, and the list of keys it trusts.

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

    with :ok <- ensure_dir(dir),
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

  # A directory that was already there keeps its mode: it may be one others need to enter.
  defp ensure_dir(dir) do
    if File.dir?(dir) do
      :ok
    else
      with :ok <- File.mkdir_p(dir), do: File.chmod(dir, 0o700)
    end
  end
end
