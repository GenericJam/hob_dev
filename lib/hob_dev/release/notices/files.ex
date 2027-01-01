defmodule HobDev.Release.Notices.Files do
  @moduledoc """
  The only place where the notices open a file or list a folder.

  What they read goes into a published app, and a package or a release can bring a link to anything
  on the computer that builds it. So each function takes a root, the folder that is trusted, and a
  path below it, and goes only where the real path, with every link followed, is inside the real
  root. The root itself may be a link.
  """

  @type refusal :: :outside | :missing

  # hob's own notices, with 600 crates in them, have 0.7 MB.
  @largest 5_000_000

  # As many as Linux follows.
  @most_links 40

  @doc "The size in bytes above which `open/4` refuses a file, unless told otherwise."
  @spec largest() :: pos_integer()
  def largest, do: @largest

  @doc "Runs `fun` with the opened file, and closes that."
  @spec open(Path.t(), Path.t(), (File.io_device() -> result), pos_integer() | :infinity) ::
          {:ok, result} | {:error, refusal() | :too_large}
        when result: var
  def open(root, path, fun, largest \\ @largest) do
    case find(root, path) do
      # A number is smaller than any atom.
      {:ok, real, %{type: :regular, size: size}} when size <= largest ->
        {:ok, File.open!(real, [:read, :binary], fun)}

      {:ok, _real, %{type: :regular}} ->
        {:error, :too_large}

      {:ok, _real, _other} ->
        {:error, :missing}

      refused ->
        refused
    end
  end

  @doc "What is in a folder, by name, with the type of each. That of a link is `:symlink`."
  @spec list(Path.t(), Path.t()) :: {:ok, [{String.t(), atom()}]} | {:error, refusal()}
  def list(root, path) do
    case find(root, path) do
      {:ok, real, %{type: :directory}} ->
        {:ok,
         for name <- real |> File.ls!() |> Enum.sort() do
           {name, File.lstat!(Path.join(real, name)).type}
         end}

      {:ok, _real, _other} ->
        {:error, :missing}

      refused ->
        refused
    end
  end

  @doc "The type of what is at `path`, or what a link there leads to."
  @spec type(Path.t(), Path.t()) :: {:ok, atom()} | {:error, refusal()}
  def type(root, path) do
    with {:ok, _real, stat} <- find(root, path), do: {:ok, stat.type}
  end

  defp find(root, path) do
    with {:ok, real_root} <- real(root),
         {:ok, real} <- real(Path.join(root, path)) do
      if List.starts_with?(Path.split(real), Path.split(real_root)),
        do: {:ok, real, File.lstat!(real)},
        else: {:error, :outside}
    end
  end

  defp real(path) do
    [top | names] = path |> Path.absname() |> Path.split()
    follow(names, top, @most_links)
  end

  # `at` has no link in it.
  defp follow([], at, _links), do: {:ok, at}
  defp follow(["." | rest], at, links), do: follow(rest, at, links)
  defp follow([".." | rest], at, links), do: follow(rest, Path.dirname(at), links)

  defp follow([name | rest], at, links) do
    path = Path.join(at, name)

    with {:ok, %{type: :symlink}} when links > 0 <- File.lstat(path),
         # Windows can't read a link that leads nowhere, nor one that was made for a file and leads to a
         # folder. It still goes through the second kind, so what is below is refused, wherever it is.
         {:ok, target} <- File.read_link(path) do
      [top | names] = target |> Path.absname(at) |> Path.split()
      follow(names ++ rest, top, links - 1)
    else
      {:ok, %{type: type}} when type != :symlink -> follow(rest, path, links)
      _nowhere_or_in_a_circle -> {:error, :missing}
    end
  end
end
