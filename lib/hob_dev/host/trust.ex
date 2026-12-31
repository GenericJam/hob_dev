defmodule HobDev.Host.Trust do
  @moduledoc """
  The machines a target takes code from: one small file for each, named after the fingerprint of its
  key, with the name it gave itself inside.

  The files are the list, and are asked every time. Nothing keeps a copy, so a machine that is
  forgotten is refused from then on by every host that uses the directory, and none of them can write
  an old list back.
  """

  alias HobDev.Push.{PrivateFile, Protocol}

  @doc "Makes the directory if it isn't there, and refuses one that others can write to."
  @spec prepare(Path.t()) :: :ok | {:error, {:open_to_others | File.posix(), Path.t()}}
  def prepare(dir), do: PrivateFile.prepare_dir(dir)

  @doc "Whether the key `fingerprint` is trusted. If its file can't be read as it was written, it isn't."
  @spec trusted?(Path.t(), String.t()) :: boolean()
  def trusted?(dir, fingerprint), do: label(dir, fingerprint) != nil

  @doc "The trusted keys, with the name each machine gave itself."
  @spec peers(Path.t()) :: {:ok, %{String.t() => String.t()}} | {:error, File.posix()}
  def peers(dir) do
    with {:ok, files} <- File.ls(dir),
         do: {:ok, for(file <- files, label = label(dir, file), into: %{}, do: {file, label})}
  end

  @doc "The name the machine with this key gave itself, or nil if the key isn't trusted."
  @spec label(Path.t(), String.t()) :: String.t() | nil
  def label(dir, fingerprint) do
    with true <- fingerprint?(fingerprint),
         {:ok, label} <- File.read(Path.join(dir, fingerprint)),
         true <- Protocol.label?(label) do
      label
    else
      _not_trusted -> nil
    end
  end

  @doc "Trusts a key from now on."
  @spec add(Path.t(), String.t(), String.t()) :: :ok | {:error, File.posix()}
  def add(dir, fingerprint, label), do: PrivateFile.write(Path.join(dir, fingerprint), label)

  @doc "Stops trusting a key. After an error it is still trusted."
  @spec forget(Path.t(), String.t()) :: :ok | {:error, File.posix()}
  def forget(dir, fingerprint) do
    # The name of a file, so it is checked before it can lead anywhere else.
    case if(fingerprint?(fingerprint),
           do: File.rm(Path.join(dir, fingerprint)),
           else: {:error, :enoent}
         ) do
      {:error, :enoent} -> :ok
      result -> result
    end
  end

  defp fingerprint?(text), do: text =~ ~r/\A[0-9a-f]{64}\z/
end
