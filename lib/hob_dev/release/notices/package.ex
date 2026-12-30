defmodule HobDev.Release.Notices.Package do
  @moduledoc "The licence files and the declared licence of one package."

  @type t :: %{
          source?: boolean(),
          version: String.t() | nil,
          declared: String.t() | nil,
          licence?: boolean(),
          texts: [{Path.t(), String.t()}],
          unreadable: [Path.t()]
        }

  # Whole words of a file name, so that MIT-LICENSE.txt, LICENSE.APL2 and logo.png.license count.
  @licence ~r/(\A|[-_. ])(un)?licen[cs]es?([-_. ]|\z)|\A(copying|copyright)([-_. ]|\z)/i
  @notice ~r/(\A|[-_. ])notices?([-_. ]|\z)/i

  @code ~w(.app .beam .c .cc .cpp .css .eex .erl .ex .exs .go .h .heex .hpp .hrl .java .js .json) ++
          ~w(.jsx .leex .lock .mjs .po .pot .py .rb .rs .scss .sh .toml .ts .tsx .xml .yaml .yml)

  # Where building and fetching leave other packages' files, or the package's own a second time.
  @built_at_top ~w(_build cover deps doc)
  @built ~w(node_modules target)

  @doc """
  What `source`, the package's folder in the project, and `shipped`, the one in the release, say
  of its licence. `source` can be `nil` or missing.

  `licence?` is whether the package has a licence of its own. A `NOTICE` isn't one, nor is the
  licence of something in a folder below. With `depth` `:top`, those folders aren't looked in.
  """
  @spec read(Path.t() | nil, Path.t(), :all | :top) :: t()
  def read(source, shipped, depth) do
    source? = source != nil and File.dir?(source)
    metadata = if source?, do: metadata(source), else: %{version: nil, declared: nil}

    {texts, unreadable} =
      for folder <- [source, shipped],
          folder != nil,
          file <- files(folder, "", depth) do
        {file, folder |> Path.join(file) |> File.read!() |> plain()}
      end
      |> Enum.uniq()
      |> Enum.split_with(&match?({_file, {:ok, _text}}, &1))

    texts = for {file, {:ok, text}} <- texts, text != "", do: {file, text}

    Map.merge(metadata, %{
      source?: source?,
      licence?: Enum.any?(texts, fn {file, _text} -> own_licence?(file) end),
      texts: texts,
      unreadable: Enum.map(unreadable, &elem(&1, 0))
    })
  end

  defp own_licence?(file) do
    case Path.split(file) do
      [name] -> name =~ @licence
      # Where the REUSE specification has them.
      [folder, _name] -> String.upcase(folder) == "LICENSES"
      _deeper -> false
    end
  end

  # Links to folders aren't followed: they can lead round in a circle.
  defp files(root, below, depth) do
    folder = Path.join(root, below)

    if File.dir?(folder) do
      folder
      |> File.ls!()
      |> Enum.sort()
      |> Enum.flat_map(fn name ->
        file = Path.join(below, name)
        path = Path.join(root, file)

        cond do
          match?({:ok, %{type: :directory}}, File.lstat(path)) ->
            if (depth == :all or below == "") and look_in?(name, below, depth),
              do: files(root, file, depth),
              else: []

          licence_file?(file) and File.regular?(path) ->
            [file]

          true ->
            []
        end
      end)
    else
      []
    end
  end

  defp look_in?(name, _below, :top), do: String.upcase(name) == "LICENSES"

  defp look_in?(name, below, :all) do
    not String.starts_with?(name, ".") and name not in @built and
      not (below == "" and name in @built_at_top)
  end

  @doc "Whether `file`, a path in a package, is by its name a licence or a notice."
  @spec licence_file?(Path.t()) :: boolean()
  def licence_file?(file) do
    name = Path.basename(file)

    String.downcase(Path.extname(name)) not in @code and
      (name =~ @licence or name =~ @notice or own_licence?(file))
  end

  @doc """
  `bytes` as UTF-8 text with line feeds, without blank lines around it. `:error` if it isn't text.
  """
  @spec plain(binary()) :: {:ok, String.t()} | :error
  def plain(bytes) do
    # Old licence files are in Latin-1, where every byte is a character.
    text =
      if String.valid?(bytes),
        do: bytes,
        else: :unicode.characters_to_binary(bytes, :latin1, :utf8)

    if text =~ ~r/[\x00-\x08\x0E-\x1F]/ do
      :error
    else
      {:ok,
       text
       |> String.replace_prefix("\uFEFF", "")
       |> String.replace(["\r\n", "\r"], "\n")
       |> String.replace(~r/\A\s*\n/u, "")
       |> String.trim_trailing()}
    end
  end

  # Hex leaves this file in every package that it fetches. Others have none.
  defp metadata(folder) do
    entries =
      case :file.consult(Path.join(folder, "hex_metadata.config")) do
        {:ok, entries} -> Map.new(for {key, value} <- entries, do: {key, value})
        {:error, _reason} -> %{}
      end

    licences =
      for licence <- List.wrap(entries["licenses"]),
          is_binary(licence),
          words = licence |> String.replace_invalid() |> String.split(),
          words != [],
          do: Enum.join(words, " ")

    %{
      version: if(is_binary(entries["version"]), do: entries["version"]),
      declared: if(licences != [], do: Enum.join(licences, ", "))
    }
  end
end
