defmodule HobDev.Release.TestSupport do
  @moduledoc """
  Hand-made Mach-O header builders and `stream_data` generators shared by the macOS release tests.
  """

  alias HobDev.Release.App

  @cpu_types %{
    i386: 0x00000007,
    x86_64: 0x01000007,
    arm: 0x0000000C,
    arm64: 0x0100000C
  }

  @file_types %{
    object: 0x1,
    executable: 0x2,
    core: 0x4,
    dylib: 0x6,
    bundle: 0x8
  }

  @spec thin_header(32 | 64, :little | :big, atom(), atom()) :: binary()
  def thin_header(bits, endian, arch, file_type) do
    cputype = Map.fetch!(@cpu_types, arch)
    ftype = Map.fetch!(@file_types, file_type)

    case {bits, endian} do
      {64, :little} ->
        <<0xCF, 0xFA, 0xED, 0xFE, cputype::little-32, 0::little-32, ftype::little-32,
          0::little-32, 0::little-32, 0::little-32, 0::little-32>>

      {64, :big} ->
        <<0xFE, 0xED, 0xFA, 0xCF, cputype::big-32, 0::big-32, ftype::big-32, 0::big-32, 0::big-32,
          0::big-32, 0::big-32>>

      {32, :little} ->
        <<0xCE, 0xFA, 0xED, 0xFE, cputype::little-32, 0::little-32, ftype::little-32,
          0::little-32, 0::little-32, 0::little-32>>

      {32, :big} ->
        <<0xFE, 0xED, 0xFA, 0xCE, cputype::big-32, 0::big-32, ftype::big-32, 0::big-32, 0::big-32,
          0::big-32>>
    end
  end

  @spec fat_header([atom()], atom() | nil, 32 | 64) :: binary()
  def fat_header(arches, slice_file_type \\ nil, fat_bits \\ 32) do
    nfat = length(arches)
    entry_size = if fat_bits == 64, do: 32, else: 20
    magic = if fat_bits == 64, do: <<0xCA, 0xFE, 0xBA, 0xBF>>, else: <<0xCA, 0xFE, 0xBA, 0xBE>>
    first_offset = 4096

    {entries, slices} =
      arches
      |> Enum.with_index()
      |> Enum.map_reduce(<<>>, fn {arch, idx}, slice_acc ->
        cputype = Map.fetch!(@cpu_types, arch)
        offset = first_offset + idx * 4096

        slice_size = 32

        entry =
          if fat_bits == 64 do
            <<cputype::big-32, 0::big-32, offset::big-64, slice_size::big-64, 12::big-32,
              0::big-32>>
          else
            <<cputype::big-32, 0::big-32, offset::big-32, slice_size::big-32, 12::big-32>>
          end

        new_acc =
          if slice_file_type do
            slice = thin_header(64, :little, arch, slice_file_type)
            pad_size = offset - (8 + nfat * entry_size + byte_size(slice_acc))
            slice_acc <> :binary.copy(<<0>>, max(pad_size, 0)) <> slice
          else
            slice_acc
          end

        {entry, new_acc}
      end)

    magic <> <<nfat::big-32>> <> IO.iodata_to_binary(entries) <> slices
  end

  @spec sample_app(keyword()) :: App.t()
  def sample_app(overrides \\ []) do
    defaults = %{
      name: "Sample Notes",
      otp_app: "sample_notes",
      version: "1.2.3",
      identifier: "com.example.sample-notes",
      publisher: "Example Co",
      release_dir: "/tmp/release",
      icons_dir: "/tmp/icons",
      description: "Plain notes app"
    }

    struct!(App, Map.merge(defaults, Map.new(overrides)))
  end

  @spec valid_xml?(String.t()) :: boolean()
  def valid_xml?(xml) do
    # Invoked via apply/3 so :xmerl stays out of the package's runtime extra_applications.
    # :xmerl_scan expects raw UTF-8 bytes rather than Unicode codepoints.
    case apply(:xmerl_scan, :string, [:binary.bin_to_list(xml), [quiet: true]]) do
      {_doc, []} -> true
      _other -> false
    end
  catch
    :exit, _reason -> false
  end

  @spec mach_o_entry_gen() :: StreamData.t({String.t(), map()})
  def mach_o_entry_gen do
    segments_gen =
      StreamData.list_of(
        StreamData.member_of([
          "Contents",
          "Resources",
          "release",
          "erts-17.1.1",
          "bin",
          "lib",
          "priv",
          "native",
          "Frameworks",
          "Sub.framework"
        ]),
        min_length: 1,
        max_length: 5
      )

    filename_gen =
      StreamData.member_of([
        "beam.smp",
        "erlexec",
        "helper",
        "libcrypto.dylib",
        "nif.so",
        "parser.bundle"
      ])

    type_gen = StreamData.member_of([:executable, :dylib, :bundle])

    {segments_gen, filename_gen, type_gen}
    |> StreamData.tuple()
    |> StreamData.map(fn {segments, filename, file_type} ->
      path = Path.join(["/tmp/App.app" | segments] ++ [filename])
      info = %{format: :mach_o, bits: 64, endian: :little, file_type: file_type, arches: [:arm64]}
      {path, info}
    end)
  end
end
