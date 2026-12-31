defmodule HobDev.Release.Notices.Package do
  @moduledoc "The licence files and the declared licence of one package."

  alias HobDev.Release.Notices
  alias HobDev.Release.Notices.Files

  @type t :: %{
          source?: boolean(),
          version: String.t() | nil,
          declared: String.t() | nil,
          licence?: boolean(),
          texts: [{Path.t(), String.t()}],
          left_out: [{Path.t(), reason()}]
        }

  @type reason :: Files.refusal() | :not_text | :too_large

  @typedoc "A folder as `Files` takes it: the root, and the path from there."
  @type place :: {Path.t(), Path.t()}

  # Whole words of a file name, so that MIT-LICENSE.txt, LICENSE.APL2 and logo.png.license count.
  # OFL.txt is what fonts come with.
  @licence ~r/(\A|[-_. ])((un)?licen[cs]es?\d?|OFL)([-_. ]|\z)|\A(copying\d?|copyright)([-_. ]|\z)/i
  @notice ~r/(\A|[-_. ])notices?([-_. ]|\z)|\Athird[-_ ]?party/i

  @code ~w(.app .beam .c .cc .cpp .css .eex .erl .ex .exs .go .h .heex .hpp .hrl .java .js .json) ++
          ~w(.jsx .leex .lock .mjs .po .pot .py .rb .rs .scss .sh .toml .ts .tsx .xml .yaml .yml)

  # Where building and fetching leave other packages' files, or the package's own a second time.
  # C sources also have folders called deps, with licences that count, but not at the top.
  @built_at_top ~w(_build cover deps doc)
  @built ~w(node_modules target)

  # What Windows-1252 has where Latin-1 has control characters. It has nothing at five places.
  @windows_1252 Map.new(
                  Enum.zip(
                    [0x80, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8A, 0x8B, 0x8C, 0x8E] ++
                      Enum.to_list(0x91..0x9C) ++ [0x9E, 0x9F],
                    ~c"€‚ƒ„…†‡ˆ‰Š‹ŒŽ‘’“”•–—˜™š›œžŸ"
                  )
                )

  @doc """
  What `source`, the package's folder in the project, and `shipped`, the one in the release, say
  of its licence. `source` can be `nil` or missing. `above` are the folders of the same repository
  that `source` is in: their licence is the package's if it has none of its own.

  `licence?` is whether the package has a licence of its own. A `NOTICE` isn't one, nor is the
  licence of something in a folder below. With `depth` `:top`, those folders aren't looked in.
  """
  @spec read(place() | nil, [place()], place(), :all | :top) :: t()
  def read(source, above, shipped, depth) do
    source? = source != nil and folder?(source)
    metadata = if source?, do: metadata(source), else: %{version: nil, declared: nil, refused: []}
    own = Enum.flat_map([source, shipped], &contents(&1, depth))

    found =
      if licence?(own),
        do: own,
        else: own ++ licence_above(above)

    refused = for {file, {:error, reason}} <- found, do: {file, reason}

    %{
      source?: source?,
      version: metadata.version,
      declared: metadata.declared,
      licence?: licence?(found),
      texts: for({file, {:ok, text}} <- Enum.uniq(found), text != "", do: {file, text}),
      left_out: Enum.uniq(metadata.refused ++ refused)
    }
  end

  # Without one, what was left out there, which may have been it.
  defp licence_above(folders) do
    contents = Enum.map(folders, &contents(&1, :top))

    Enum.find(contents, &licence?/1) ||
      for {_file, {:error, _reason}} = left_out <- Enum.concat(contents), do: left_out
  end

  defp contents(nil, _depth), do: []

  defp contents({root, folder} = place, depth) do
    case Files.type(root, folder) do
      # Only a part of a repository can be a link.
      {:error, :outside} ->
        [{folder, {:error, :outside}}]

      _inside ->
        for file <- files(place, "", depth), do: {file, read_text(root, Path.join(folder, file))}
    end
  end

  defp folder?({root, folder}), do: Files.type(root, folder) == {:ok, :directory}

  @doc "The text of the file at `path` below `root`."
  @spec read_text(Path.t(), Path.t()) :: {:ok, String.t()} | {:error, reason()}
  def read_text(root, path) do
    with {:ok, bytes} <- Files.open(root, path, &IO.binread(&1, :eof)),
         :error <- plain(bytes),
         do: {:error, :not_text}
  end

  defp licence?(contents) do
    Enum.any?(contents, fn {file, read} ->
      match?({:ok, text} when text != "", read) and own_licence?(file)
    end)
  end

  # What ends in .license is, for the REUSE specification, about the one file beside it. A README
  # among the licences is about them.
  defp own_licence?(file) do
    case Path.split(file) do
      [name] -> name =~ @licence and Path.extname(name) != ".license" and not readme?(name)
      [folder, name] -> licences_folder?(folder) and not readme?(name)
      _deeper -> false
    end
  end

  defp readme?(name), do: name =~ ~r/readme/i

  # Where the REUSE specification has the texts.
  defp licences_folder?(folder), do: String.upcase(folder) == "LICENSES"

  # A linked folder isn't looked into, as links can lead round in a circle. If it is in the package,
  # it is found at its own place; if not, it is returned, to be named as left out.
  #
  # Another project inside, such as an example, isn't the package, and has the notices and
  # dependencies of its own.
  defp files({root, folder} = place, below, depth) do
    with {:ok, entries} <- Files.list(root, Path.join(folder, below)),
         true <- below == "" or not List.keymember?(entries, "mix.exs", 0) do
      Enum.flat_map(entries, fn {name, type} ->
        file = Path.join(below, name)
        enter? = (depth == :all or below == "") and look_in?(name, below, depth)

        cond do
          type == :directory -> if enter?, do: files(place, file, depth), else: []
          type in [:regular, :symlink] and licence_file?(file) -> [file]
          type == :symlink and enter? and leads_out?(Path.join(root, folder), file) -> [file]
          true -> []
        end
      end)
    else
      _none_or_another -> []
    end
  end

  # Only for a folder: any other file would have been passed over anyway.
  defp leads_out?(package, path),
    do: Files.type(package, path) == {:error, :outside} and File.dir?(Path.join(package, path))

  defp look_in?(name, _below, :top), do: licences_folder?(name)

  defp look_in?(name, below, :all) do
    not String.starts_with?(name, ".") and name not in @built and
      not (below == "" and name in @built_at_top)
  end

  @doc "Whether `file`, a path in a package, is by its name a licence or a notice."
  @spec licence_file?(Path.t()) :: boolean()
  def licence_file?(file) do
    name = Path.basename(file)

    # Not what hob_dev itself wrote: the next notices would have it inside, and so on.
    String.downcase(Path.extname(name)) not in @code and name != Notices.file_name() and
      (name =~ @licence or name =~ @notice or
         file |> Path.dirname() |> Path.basename() |> licences_folder?())
  end

  @doc """
  `bytes` as UTF-8 text with line feeds, without blank lines around it. `:error` if it isn't text.
  """
  @spec plain(binary()) :: {:ok, String.t()} | :error
  def plain(bytes) do
    text = if String.valid?(bytes), do: bytes, else: from_windows_1252(bytes)

    if text == :error or text =~ ~r/[\x00-\x08\x0E-\x1F\x7F-\x9F]/u do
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

  # What old licence files are in. Latin-1 is the same but for characters that no text has.
  defp from_windows_1252(bytes) do
    if bytes =~ ~r/[\x81\x8D\x8F\x90\x9D]/,
      do: :error,
      else: for(<<byte <- bytes>>, into: "", do: <<Map.get(@windows_1252, byte, byte)::utf8>>)
  end

  # Hex leaves this file in every package that it fetches. Others have none.
  @metadata "hex_metadata.config"

  defp metadata({root, folder}) do
    {terms, refused} =
      case Files.open(root, Path.join(folder, @metadata), &terms/1) do
        {:ok, terms} -> {terms, []}
        {:error, :missing} -> {[], []}
        {:error, reason} -> {[], [{@metadata, reason}]}
      end

    entries = Map.new(for {key, value} <- terms, do: {key, value})

    licences =
      for licence <- list(entries["licenses"]),
          is_binary(licence),
          words = licence |> String.replace_invalid() |> String.split(),
          words != [],
          do: Enum.join(words, " ")

    %{
      version: if(is_binary(entries["version"]), do: entries["version"]),
      declared: if(licences != [], do: Enum.join(licences, ", ")),
      refused: refused
    }
  end

  # As :file.consult/1, which opens the file itself. Nothing if one of them can't be read.
  defp terms(device) do
    :ok = :io.setopts(device, encoding: :utf8)

    fn -> :io.read(device, ~c"") end
    |> Stream.repeatedly()
    |> Enum.reduce_while([], fn
      {:ok, term}, terms -> {:cont, [term | terms]}
      :eof, terms -> {:halt, terms}
      {:error, _reason}, _terms -> {:halt, []}
    end)
  end

  defp list(term), do: if(is_list(term) and not List.improper?(term), do: term, else: [])
end
