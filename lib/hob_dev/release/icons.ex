defmodule HobDev.Release.Icons do
  @moduledoc """
  Whether a project has the icons that `mix hob.icon --platforms` makes for the packages, and
  whether they are still those of its picture.
  """

  alias HobDev.Release

  @branding "priv/branding"
  @source "#{@branding}/icon.png"
  @small_source "#{@branding}/icon-small.png"

  # The picture of a new project: priv/templates/hob.new/icon.png in GenericJam/hob_new. When it changes
  # there, `sha256sum` of the new one is added here, and the old one stays for the projects that have it.
  @defaults ["380b2c88faf67023aa94b28d98ddad6370ae9e74bbcc201e91e9f8595d57f6c5"]

  # Git writes files in any order, so both can be of the same moment.
  @tolerance_seconds 2

  @doc "Where `mix hob.icon --platforms` puts the icons, below the project's folder."
  @spec folder() :: Path.t()
  def folder, do: "#{@branding}/generated"

  @doc """
  What is wrong with the icons for `system` in the project at `root`, as sentences. `identifier` is
  `nil` when it isn't known; on Linux the icons are named after it.
  """
  @spec problems(Release.system(), Path.t(), String.t() | nil) :: [String.t()]
  def problems(system, root, identifier) do
    made =
      for path <- made(system, Path.join(root, folder()), identifier),
          time = changed(path),
          do: time

    sources =
      for path <- [@source, @small_source], time = changed(Path.join(root, path)), do: time

    cond do
      changed(Path.join(root, @source)) == nil ->
        [
          "There is no icon: #{@source} is missing. This installs a picture and makes the " <>
            "packages' icons: mix hob.icon --source PATH --platforms"
        ]

      made == [] ->
        named = if system == :linux and identifier, do: " named #{identifier}.png", else: ""

        [
          "There are no icons for #{Release.name(system)}#{named} in #{folder()}. " <>
            "This makes them: mix hob.icon --platforms"
        ]

      # The newest: all are made at once, but git pull writes only those that differ from before.
      Enum.max(made) + @tolerance_seconds < Enum.max(sources) ->
        [
          "The icons in #{folder()} are older than the picture they are made from. " <>
            "This makes them again: mix hob.icon --platforms"
        ]

      true ->
        []
    end
  end

  @doc "What to know about the picture in the project at `root`, as sentences."
  @spec warnings(Path.t()) :: [String.t()]
  def warnings(root) do
    with {:ok, picture} <- root |> Path.join(@source) |> File.read(),
         digest = :sha256 |> :crypto.hash(picture) |> Base.encode16(case: :lower),
         true <- digest in @defaults do
      [
        "The app has the icon of every new hob project. This installs your own picture: " <>
          "mix hob.icon --source PATH --platforms"
      ]
    else
      # Another picture, or none, which `problems/3` reports.
      _own_or_none -> []
    end
  end

  defp made(:macos, folder, _identifier), do: [Path.join(folder, "icon.icns")]
  defp made(:windows, folder, _identifier), do: [Path.join(folder, "icon.ico")]

  defp made(:linux, folder, identifier) do
    hicolor = Path.join(folder, "hicolor")

    for size <- list(hicolor),
        icons = Path.join([hicolor, size, "apps"]),
        icon <- list(icons),
        identifier == nil or icon == identifier <> ".png",
        do: Path.join(icons, icon)
  end

  defp list(folder) do
    case File.ls(folder) do
      {:ok, names} -> names
      {:error, _reason} -> []
    end
  end

  # `nil` if there is no such file.
  defp changed(path) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{type: :regular, mtime: time}} -> time
      _none -> nil
    end
  end
end
