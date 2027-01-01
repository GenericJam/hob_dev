defmodule HobDev.Release.TestSupport do
  @moduledoc "Hand-made apps, releases, names and Mach-O files for the packagers' tests."

  use ExUnitProperties

  alias HobDev.Release.App
  alias HobDev.TestSupport.Files

  # A test that reads XML makes xmerl reachable with Mix.ensure_application!/1. Nothing in
  # hob_dev itself needs it.
  @compile {:no_warn_undefined, [:xmerl_scan, :xmerl_lib, :xmerl_xpath]}

  @cpus %{x86_64: 0x01000007, arm64: 0x0100000C, i386: 7}
  @file_types %{object: 1, executable: 2, dylib: 6, bundle: 8, dsym: 10}

  @doc "A thin Mach-O header, with some bytes after it."
  @spec thin(atom(), atom(), 32 | 64, :little | :big) :: binary()
  def thin(file_type, arch \\ :arm64, bits \\ 64, endian \\ :little) do
    magic = if bits == 64, do: 0xFEEDFACF, else: 0xFEEDFACE
    fields = [magic, @cpus[arch], 0, @file_types[file_type], 0, 0, 0, 0]

    for field <- fields, into: <<>> do
      if endian == :little, do: <<field::little-32>>, else: <<field::32>>
    end
  end

  @doc """
  A universal file holding `slices`. `move` changes the `{offset, size}` list its table gets, and
  not where the slices are.
  """
  @spec universal([binary()], 32 | 64, ([{integer(), integer()}] -> [{integer(), integer()}])) ::
          binary()
  def universal(slices, bits \\ 32, move \\ & &1) do
    table_end = 8 + length(slices) * if(bits == 64, do: 32, else: 20)

    {places, _end} =
      Enum.map_reduce(slices, table_end, fn slice, offset ->
        {{offset, byte_size(slice)}, offset + byte_size(slice)}
      end)

    table =
      for {offset, size} <- move.(places), into: <<>> do
        if bits == 64,
          do: <<0::64, offset::64, size::64, 0::64>>,
          else: <<0::64, offset::32, size::32, 0::32>>
      end

    magic = if bits == 64, do: 0xCAFEBABF, else: 0xCAFEBABE
    <<magic::32, length(slices)::32, table::binary, IO.iodata_to_binary(slices)::binary>>
  end

  @spec sample_app(keyword()) :: App.t()
  def sample_app(overrides \\ []) do
    struct!(
      %App{
        name: "Sample Notes",
        otp_app: "sample_notes",
        version: "1.2.3",
        identifier: "com.example.sample-notes",
        publisher: "Example Co",
        release_dir: "/nowhere/release",
        icons_dir: "/nowhere/icons"
      },
      overrides
    )
  end

  @doc "Writes `files`, a map of path to contents, under `dir`. Contents `{:link, to}` is a symlink."
  @spec write_tree!(Path.t(), %{Path.t() => binary() | {:link, String.t()}}) :: Path.t()
  def write_tree!(dir, files) do
    # Links last: on Windows one to a folder has to be made when the folder is there.
    for {path, contents} <- Enum.sort_by(files, &match?({_path, {:link, _target}}, &1)) do
      path = Path.join(dir, path)
      File.mkdir_p!(Path.dirname(path))

      case contents do
        {:link, target} -> Files.link!(target, path)
        bytes -> File.write!(path, bytes)
      end

      if bytes = is_binary(contents) && contents, do: make_runnable(path, bytes)
    end

    dir
  end

  defp make_runnable(path, "#!" <> _script), do: File.chmod!(path, 0o755)
  defp make_runnable(_path, _bytes), do: :ok

  @doc "Reads a property list with xmerl. A dictionary becomes a map."
  @spec read_plist!(String.t()) :: term()
  def read_plist!(xml) do
    {:plist, _attributes, content} = xml |> read_xml!() |> :xmerl_lib.simplify_element()
    [value] = elements(content)
    plist_value(value)
  end

  defp elements(content), do: Enum.filter(content, &is_tuple/1)

  defp plist_value({:dict, _attributes, content}) do
    content
    |> elements()
    |> Enum.chunk_every(2)
    |> Map.new(fn [{:key, _attributes, key}, value] -> {text(key), plist_value(value)} end)
  end

  defp plist_value({:array, _attributes, content}),
    do: content |> elements() |> Enum.map(&plist_value/1)

  defp plist_value({:string, _attributes, content}), do: text(content)
  defp plist_value({boolean, _attributes, []}) when boolean in [true, false], do: boolean

  defp text(content), do: content |> Enum.concat() |> List.to_string()

  @doc "Reads XML with xmerl, which raises if it is malformed."
  @spec read_xml!(String.t()) :: tuple()
  def read_xml!(xml) do
    {root, []} = :xmerl_scan.string(:binary.bin_to_list(xml), quiet: true)
    root
  end

  @doc "The texts or attribute values that an XPath finds."
  @spec xml_values(tuple(), String.t()) :: [String.t()]
  def xml_values(root, path) do
    for found <- :xmerl_xpath.string(String.to_charlist(path), root) do
      value =
        case found do
          {:xmlAttribute, _, _, _, _, _, _, _, value, _} -> value
          {:xmlText, _, _, _, value, _} -> value
        end

      List.to_string(value)
    end
  end

  @doc """
  What an XML parser gives back for `text`: without the characters XML can't hold, and with every
  line ending a line feed.
  """
  @spec representable(String.t()) :: String.t()
  def representable(text) do
    # In this order: a character that is left out may have stood between \r and \n.
    kept =
      for <<char::utf8 <- String.replace_invalid(text, "")>>,
          char in [?\t, ?\n, ?\r] or
            (char >= 0x20 and char not in 0xD800..0xDFFF and char not in [0xFFFE, 0xFFFF]),
          into: "",
          do: <<char::utf8>>

    String.replace(kept, ["\r\n", "\r"], "\n")
  end

  @doc "Text with the characters that break quoting, escaping and paths."
  @spec awkward_text() :: StreamData.t(String.t())
  def awkward_text do
    one_of([
      string(:printable, max_length: 40),
      string([
        ?a..?c,
        ?/,
        ?:,
        ?.,
        ?\s,
        ?-,
        ?',
        ?",
        ?$,
        ?(,
        ?),
        ?`,
        ?\\,
        ?&,
        ?<,
        ?>,
        ?\n,
        ?\r,
        ?é
      ]),
      binary(max_length: 40)
    ])
  end

  # What means something to cmd.exe, PowerShell, Inno Setup, Pascal, XML or a file system.
  @awkward ~w({ } {{ }} {# {#emit # ; " "" ' '' ’ “ & && ^ % %PATH% ! $ ` < > ]]> &amp; / \\ : * ?) ++
             ~w(| . .. ~ = \( \)) ++
             ["{app}", "\\ ", "CON", "nul.txt", "é", "日本", "😀", " "]

  @doc "One line of text somebody could call an app or a company."
  @spec one_line_text() :: StreamData.t(String.t())
  def one_line_text do
    [member_of(@awkward), string(:alphanumeric, max_length: 4), string(:printable, length: 1)]
    |> one_of()
    |> list_of(min_length: 1, max_length: 12)
    |> map(&Enum.join/1)
    |> filter(&(String.trim(&1) != "" and not (&1 =~ ~r/[\p{Cc}\p{Zl}\p{Zp}]/u)))
  end

  @spec identifier() :: StreamData.t(String.t())
  def identifier do
    string([?a..?z, ?0..?9], min_length: 1, max_length: 12)
    |> list_of(min_length: 2, max_length: 4)
    |> map(&Enum.join(&1, "."))
  end

  @doc "An app every packager takes, with awkward names."
  @spec app() :: StreamData.t(App.t())
  def app do
    # com1 and lpt1 are the only names reserved on Windows that are this long.
    otp_app =
      {string(?a..?z, length: 1), string([?a..?z, ?0..?9, ?_], min_length: 3, max_length: 20)}
      |> map(fn {first, rest} -> first <> rest end)
      |> filter(&(not String.match?(&1, ~r/\A(com|lpt)[1-9]\z/)))

    number = one_of([integer(0..20), integer(0..65_535)])

    version =
      map({number, number, number, member_of(["", "-rc.1", "-alpha.2+build.99", "+abc123"])}, fn
        {major, minor, patch, rest} -> "#{major}.#{minor}.#{patch}#{rest}"
      end)

    [name: one_line_text(), publisher: one_line_text(), otp_app: otp_app, version: version]
    |> Keyword.merge(identifier: identifier(), description: string(:printable, max_length: 40))
    |> fixed_map()
    |> map(&(&1 |> Map.to_list() |> sample_app()))
  end
end
