defmodule HobDev.Push.Targets do
  @moduledoc """
  The targets this user is paired with, by the names they are called by: one small file for each.

  They belong to the user and not to a project. A pairing is between two machines, and a person types its
  words once, whichever app is worked on. A target runs one app at a time on its port, and says which when
  it is connected to, so a push to one that runs another app is refused.
  """

  alias HobDev.Push
  alias HobDev.Push.{Address, PrivateFile}

  @default_port 4051

  # Not the name alone: Windows takes `con.json` for a device.
  @prefix "target-"
  @suffix ".json"

  @doc "The port `mix hob.host` listens on, unless told otherwise."
  @spec default_port() :: :inet.port_number()
  def default_port, do: @default_port

  @doc "Where this user's key as a development machine and the targets are kept."
  @spec default_dir() :: Path.t()
  def default_dir, do: Path.join(:filename.basedir(:user_data, "hob_dev"), "push")

  @doc "Whether a target can be called this. It is in a file's name, and typed on a command line."
  @spec name?(String.t()) :: boolean()
  def name?(name), do: name =~ ~r/\A[a-z0-9][a-z0-9_-]{0,31}\z/

  @doc "Every target. One damaged file is an error, so that nobody misses its target in a push to all."
  @spec all(Path.t()) ::
          {:ok, %{String.t() => Push.target()}} | {:error, {:damaged | File.posix(), Path.t()}}
  def all(dir) do
    case File.ls(dir) do
      {:ok, files} ->
        Enum.reduce_while(files, {:ok, %{}}, fn file, {:ok, targets} ->
          with name when name != nil <- name_in(file),
               {:ok, target} <- read(Path.join(dir, file)) do
            {:cont, {:ok, Map.put(targets, name, target)}}
          else
            nil -> {:cont, {:ok, targets}}
            {:error, reason} -> {:halt, {:error, {reason, Path.join(dir, file)}}}
          end
        end)

      {:error, :enoent} ->
        {:ok, %{}}

      {:error, reason} ->
        {:error, {reason, dir}}
    end
  end

  defp name_in(file) do
    name = file |> String.replace_prefix(@prefix, "") |> String.replace_suffix(@suffix, "")
    if file == @prefix <> name <> @suffix and name?(name), do: name
  end

  defp read(path) do
    with {:ok, text} <- File.read(path),
         {:ok, %{"address" => address, "fingerprint" => fingerprint}}
         when is_binary(address) and is_binary(fingerprint) <- JSON.decode(text),
         {:ok, {ip, port}} <- Address.parse(address, @default_port),
         true <- fingerprint =~ ~r/\A[0-9a-f]{64}\z/ do
      {:ok, %{address: ip, port: port, fingerprint: fingerprint}}
    else
      {:error, reason} when is_atom(reason) and reason != :invalid -> {:error, reason}
      _damaged -> {:error, :damaged}
    end
  end

  @doc """
  Keeps a target under `name`, or under one of its own if that is nil: the name it has, or else `default`,
  with a number if another target has that. Returns the name, and whether another target had it before.

  A target that was here under another name has only the new one from then on. It is the same one if it shows
  the same key on the same port. Its address may have changed.
  """
  @spec save(Path.t(), String.t() | nil, String.t(), Push.target()) ::
          {:ok, String.t(), replaced? :: boolean()}
          | {:error, {:damaged | File.posix(), Path.t()}}
  def save(dir, name, default, target) do
    with {:ok, targets} <- all(dir) do
      {same, others} = Enum.split_with(targets, fn {_name, known} -> same?(known, target) end)
      had = Enum.map(same, &elem(&1, 0))
      others = Map.new(others)
      name = name || List.first(Enum.sort(had)) || free(default, others)

      json =
        JSON.encode!(%{
          address: Address.to_text({target.address, target.port}, @default_port),
          fingerprint: target.fingerprint
        })

      case PrivateFile.write(path(dir, name), json) do
        :ok ->
          with :ok <- delete_each(dir, had -- [name]),
               do: {:ok, name, is_map_key(others, name)}

        {:error, reason} ->
          {:error, {reason, path(dir, name)}}
      end
    end
  end

  defp same?(one, other), do: {one.fingerprint, one.port} == {other.fingerprint, other.port}

  defp free(name, others) do
    [name]
    |> Stream.concat(Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{name}-#{&1}"))
    |> Enum.find(&(not is_map_key(others, &1)))
  end

  defp delete_each(dir, names) do
    Enum.reduce_while(names, :ok, fn name, :ok ->
      case delete(dir, name) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {reason, path(dir, name)}}}
      end
    end)
  end

  @doc "Forgets a target. It still trusts this machine until it is told to forget it too."
  @spec delete(Path.t(), String.t()) :: :ok | {:error, File.posix()}
  def delete(dir, name), do: File.rm(path(dir, name))

  defp path(dir, name), do: Path.join(dir, @prefix <> name <> @suffix)
end
