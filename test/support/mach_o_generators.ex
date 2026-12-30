defmodule HobDev.Release.TestSupport do
  @moduledoc "Hand-made Mach-O files, releases and apps for the macOS packager's tests."

  use ExUnitProperties

  alias HobDev.Release.App

  # A test that reads plists makes xmerl reachable with Mix.ensure_application!/1. Nothing in
  # hob_dev itself needs it.
  @compile {:no_warn_undefined, [:xmerl_scan, :xmerl_lib]}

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
    for {path, contents} <- files do
      path = Path.join(dir, path)
      File.mkdir_p!(Path.dirname(path))

      case contents do
        {:link, target} -> File.ln_s!(target, path)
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
    {document, []} = :xmerl_scan.string(:binary.bin_to_list(xml), quiet: true)
    {:plist, _attributes, content} = :xmerl_lib.simplify_element(document)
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

  @doc "Names with the characters that break quoting, escaping and paths."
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
end
