defmodule HobDev.Release.Notices.Package do
  @moduledoc "The licence files and the declared licence of one package."

  alias HobDev.Release.Notices

  @type t :: %{
          source?: boolean(),
          version: String.t() | nil,
          declared: String.t() | nil,
          licence?: boolean(),
          texts: [{Path.t(), String.t()}],
          left_out: [{Path.t(), reason()}]
        }

  @typedoc "Why a file isn't read. `:link` is one that isn't sure to lead to a file in the package."
  @type reason :: :link | :not_text | :too_large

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

  # hob's own notices, with 600 crates in them, have 0.7 MB.
  @largest 5_000_000

  # What Windows-1252 has where Latin-1 has control characters. It has nothing at five places.
  @windows_1252 Map.new(
                  Enum.zip(
                    [0x80, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8A, 0x8B, 0x8C, 0x8E] ++
                      Enum.to_list(0x91..0x9C) ++ [0x9E, 0x9F],
                    ~c"€‚ƒ„…†‡ˆ‰Š‹ŒŽ‘’“”•–—˜™š›œžŸ"
                  )
                )

  @doc "The size in bytes above which a file isn't read."
  @spec largest() :: pos_integer()
  def largest, do: @largest

  @doc """
  What `source`, the package's folder in the project, and `shipped`, the one in the release, say
  of its licence. `source` can be `nil` or missing. `above` are the folders of the same repository
  that `source` is in: their licence is the package's if it has none of its own.

  `licence?` is whether the package has a licence of its own. A `NOTICE` isn't one, nor is the
  licence of something in a folder below. With `depth` `:top`, those folders aren't looked in.
  """
  @spec read(Path.t() | nil, [Path.t()], Path.t(), :all | :top) :: t()
  def read(source, above, shipped, depth) do
    source? = source != nil and File.dir?(source)
    metadata = if source?, do: metadata(source), else: %{version: nil, declared: nil}
    own = Enum.flat_map([source, shipped], &contents(&1, depth))

    found =
      if licence?(own),
        do: own,
        else: own ++ licence_above(above)

    Map.merge(metadata, %{
      source?: source?,
      licence?: licence?(found),
      texts: for({file, {:ok, text}} <- Enum.uniq(found), text != "", do: {file, text}),
      left_out: for({file, {:error, reason}} <- found, uniq: true, do: {file, reason})
    })
  end

  # Without one, what was left out there, which may have been it.
  defp licence_above(folders) do
    contents = Enum.map(folders, &contents(&1, :top))

    Enum.find(contents, &licence?/1) ||
      for {_file, {:error, _reason}} = left_out <- Enum.concat(contents), do: left_out
  end

  defp contents(nil, _depth), do: []

  defp contents(folder, depth) do
    for file <- files(folder, "", depth), do: {file, read_text(folder, file)}
  end

  @doc """
  The text of `file`, a path in the package in `folder`. A link that leads out of it isn't
  followed: the text goes into a published app, and could be anything on this computer.
  """
  @spec read_text(Path.t(), Path.t()) :: {:ok, String.t()} | {:error, reason() | :missing}
  def read_text(folder, file) do
    with {:ok, path} <- readable(folder, file),
         :error <- path |> File.read!() |> plain(),
         do: {:error, :not_text}
  end

  defp readable(folder, file) do
    path = Path.join(folder, file)

    case File.lstat(path) do
      {:ok, %{type: :regular}} ->
        small(path)

      {:ok, %{type: :symlink}} ->
        if Path.safe_relative(file, folder) != :error and File.regular?(path),
          do: small(path),
          else: {:error, :link}

      _other ->
        {:error, :missing}
    end
  end

  defp small(path),
    do: if(File.stat!(path).size > @largest, do: {:error, :too_large}, else: {:ok, path})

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

  # Links to folders aren't followed: they can lead round in a circle. Another project inside, such
  # as an example, isn't the package, and has the notices and dependencies of its own.
  defp files(root, below, depth) do
    folder = Path.join(root, below)

    if File.dir?(folder) and (below == "" or not File.exists?(Path.join(folder, "mix.exs"))) do
      folder
      |> File.ls!()
      |> Enum.sort()
      |> Enum.flat_map(fn name ->
        file = Path.join(below, name)
        path = Path.join(root, file)

        case File.lstat(path) do
          {:ok, %{type: :directory}} ->
            if (depth == :all or below == "") and look_in?(name, below, depth),
              do: files(root, file, depth),
              else: []

          {:ok, %{type: type}} when type in [:regular, :symlink] ->
            if licence_file?(file), do: [file], else: []

          _other ->
            []
        end
      end)
    else
      []
    end
  end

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

    if text == :error or text =~ ~r/[\x00-\x08\x0E-\x1F]/ do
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
  defp metadata(folder) do
    entries =
      with {:ok, path} <- readable(folder, "hex_metadata.config"),
           {:ok, entries} <- :file.consult(path) do
        Map.new(for {key, value} <- entries, do: {key, value})
      else
        {:error, _reason} -> %{}
      end

    licences =
      for licence <- list(entries["licenses"]),
          is_binary(licence),
          words = licence |> String.replace_invalid() |> String.split(),
          words != [],
          do: Enum.join(words, " ")

    %{
      version: if(is_binary(entries["version"]), do: entries["version"]),
      declared: if(licences != [], do: Enum.join(licences, ", "))
    }
  end

  defp list(term), do: if(is_list(term) and not List.improper?(term), do: term, else: [])
end
