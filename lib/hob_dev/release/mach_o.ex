defmodule HobDev.Release.MachO do
  @moduledoc """
  Parses Mach-O and universal (fat) headers directly in Elixir so packaging works on any OS
  without calling `file(1)` or `otool(1)`.
  """

  @type file_type ::
          :object
          | :executable
          | :fvmlib
          | :core
          | :preload
          | :dylib
          | :dylinker
          | :bundle
          | :dylib_stub
          | :dsym
          | :kext_bundle
          | :unknown

  @type arch :: :i386 | :x86_64 | :arm | :arm64 | :ppc | :ppc64 | {:unknown, non_neg_integer()}

  @type info :: %{
          format: :mach_o | :fat,
          bits: 32 | 64 | nil,
          endian: :little | :big,
          file_type: file_type() | nil,
          arches: [arch()]
        }

  @max_fat_arches 20
  @max_fat_align 31
  @header_read_bytes 32

  @doc """
  Parses a Mach-O or universal binary header from `bytes`.

  Returns `:not_mach_o` for truncated, corrupt, or non-Mach-O input and never raises.
  Java `.class` files share the `0xCAFEBABE` magic with 32-bit fat binaries, so fat headers
  require `1..#{@max_fat_arches}` architectures and plausible slice table entries.
  """
  @spec parse_header(binary()) :: {:ok, info()} | :not_mach_o
  def parse_header(bytes) when is_binary(bytes) do
    case bytes do
      <<0xCF, 0xFA, 0xED, 0xFE, rest::binary>> -> parse_thin(rest, 64, :little)
      <<0xFE, 0xED, 0xFA, 0xCF, rest::binary>> -> parse_thin(rest, 64, :big)
      <<0xCE, 0xFA, 0xED, 0xFE, rest::binary>> -> parse_thin(rest, 32, :little)
      <<0xFE, 0xED, 0xFA, 0xCE, rest::binary>> -> parse_thin(rest, 32, :big)
      <<0xCA, 0xFE, 0xBA, 0xBE, nfat::big-32, rest::binary>> -> parse_fat(nfat, rest, 32, bytes)
      <<0xCA, 0xFE, 0xBA, 0xBF, nfat::big-32, rest::binary>> -> parse_fat(nfat, rest, 64, bytes)
      _other -> :not_mach_o
    end
  end

  @doc """
  Inspects the header of a regular file on disk without reading the whole file.

  Symlinks and directories return `:not_mach_o` so callers never sign symlink targets or
  double-sign files outside the bundle.
  """
  @spec inspect_file(Path.t()) :: {:ok, info()} | :not_mach_o | {:error, File.posix()}
  def inspect_file(path) do
    with {:ok, %File.Stat{type: :regular, size: size}} <- File.lstat(path) do
      if size < 8 do
        :not_mach_o
      else
        read_header_from_file(path, size)
      end
    else
      {:ok, %File.Stat{}} -> :not_mach_o
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  True when `info` represents a Mach-O image that `codesign` signs (`:executable`,
  `:dylib`, or `:bundle`, or a fat binary containing one).
  """
  @spec signable?(info()) :: boolean()
  def signable?(%{file_type: file_type}) when file_type in [:executable, :dylib, :bundle],
    do: true

  def signable?(%{format: :fat, file_type: nil}), do: true
  def signable?(_info), do: false

  defp parse_thin(rest, bits, endian) do
    min_rest = if bits == 64, do: 28, else: 24

    if byte_size(rest) >= min_rest do
      <<cputype_bytes::binary-4, _cpusub::binary-4, filetype_bytes::binary-4, _::binary>> = rest

      {:ok,
       thin_info(
         bits,
         endian,
         decode_u32(cputype_bytes, endian),
         decode_u32(filetype_bytes, endian)
       )}
    else
      :not_mach_o
    end
  end

  defp decode_u32(<<value::little-32>>, :little), do: value
  defp decode_u32(<<value::big-32>>, :big), do: value

  defp thin_info(bits, endian, cputype, filetype) do
    %{
      format: :mach_o,
      bits: bits,
      endian: endian,
      file_type: decode_file_type(filetype),
      arches: [decode_arch(cputype)]
    }
  end

  defp parse_fat(nfat, rest, fat_bits, full_bytes) when nfat in 1..@max_fat_arches do
    entry_size = if fat_bits == 64, do: 32, else: 20
    table_end = 8 + nfat * entry_size

    with {:ok, slices} <- parse_fat_slices(rest, nfat, fat_bits, table_end, []) do
      file_type = slice_file_type_from_binary(full_bytes, slices)
      {:ok, fat_info(slices, file_type)}
    end
  end

  defp parse_fat(_nfat, _rest, _fat_bits, _full_bytes), do: :not_mach_o

  defp parse_fat_slices(_rest, 0, _fat_bits, _table_end, acc), do: {:ok, Enum.reverse(acc)}

  defp parse_fat_slices(rest, remaining, 32, table_end, acc) do
    case rest do
      <<cputype::big-32, _cpusub::big-32, offset::big-32, size::big-32, align::big-32,
        tail::binary>>
      when offset >= table_end and size > 0 and align <= @max_fat_align ->
        slice = %{arch: decode_arch(cputype), offset: offset, size: size}
        parse_fat_slices(tail, remaining - 1, 32, table_end, [slice | acc])

      _invalid ->
        :not_mach_o
    end
  end

  defp parse_fat_slices(rest, remaining, 64, table_end, acc) do
    case rest do
      <<cputype::big-32, _cpusub::big-32, offset::big-64, size::big-64, align::big-32,
        _reserved::big-32, tail::binary>>
      when offset >= table_end and size > 0 and align <= @max_fat_align ->
        slice = %{arch: decode_arch(cputype), offset: offset, size: size}
        parse_fat_slices(tail, remaining - 1, 64, table_end, [slice | acc])

      _invalid ->
        :not_mach_o
    end
  end

  defp fat_info(slices, file_type) do
    %{
      format: :fat,
      bits: nil,
      endian: :big,
      file_type: file_type,
      arches: Enum.map(slices, & &1.arch)
    }
  end

  defp slice_file_type_from_binary(full_bytes, [%{offset: offset, size: size} | _]) do
    if offset + size <= byte_size(full_bytes) do
      case binary_part(full_bytes, offset, min(@header_read_bytes, size)) |> parse_header() do
        {:ok, %{format: :mach_o, file_type: file_type}} -> file_type
        _other -> nil
      end
    end
  end

  defp read_header_from_file(path, file_size) do
    case :file.open(path, [:read, :raw, :binary]) do
      {:ok, fd} ->
        try do
          read_open_file(fd, file_size)
        after
          :file.close(fd)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_open_file(fd, file_size) do
    case :file.pread(fd, 0, min(@header_read_bytes, file_size)) do
      {:ok, <<0xCA, 0xFE, 0xBA, 0xBE, nfat::big-32, _::binary>>} ->
        read_fat_from_file(fd, file_size, nfat, 32)

      {:ok, <<0xCA, 0xFE, 0xBA, 0xBF, nfat::big-32, _::binary>>} ->
        read_fat_from_file(fd, file_size, nfat, 64)

      {:ok, bytes} ->
        parse_header(bytes)

      :eof ->
        :not_mach_o

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_fat_from_file(fd, file_size, nfat, fat_bits) when nfat in 1..@max_fat_arches do
    entry_size = if fat_bits == 64, do: 32, else: 20
    table_end = 8 + nfat * entry_size

    with true <- table_end <= file_size,
         {:ok, table} <- :file.pread(fd, 8, nfat * entry_size),
         {:ok, slices} <- parse_fat_slices(table, nfat, fat_bits, table_end, []),
         true <- Enum.all?(slices, &(&1.offset + &1.size <= file_size)),
         {:ok, file_type} <- read_fat_slice_type(fd, slices) do
      {:ok, fat_info(slices, file_type)}
    else
      false -> :not_mach_o
      :not_mach_o -> :not_mach_o
      :eof -> :not_mach_o
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_fat_from_file(_fd, _file_size, _nfat, _fat_bits), do: :not_mach_o

  defp read_fat_slice_type(fd, [%{offset: offset, size: size} | _]) do
    case :file.pread(fd, offset, min(@header_read_bytes, size)) do
      {:ok, slice_bytes} ->
        case parse_header(slice_bytes) do
          {:ok, %{format: :mach_o, file_type: file_type}} -> {:ok, file_type}
          _other -> :not_mach_o
        end

      :eof ->
        :not_mach_o

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp decode_file_type(0x1), do: :object
  defp decode_file_type(0x2), do: :executable
  defp decode_file_type(0x3), do: :fvmlib
  defp decode_file_type(0x4), do: :core
  defp decode_file_type(0x5), do: :preload
  defp decode_file_type(0x6), do: :dylib
  defp decode_file_type(0x7), do: :dylinker
  defp decode_file_type(0x8), do: :bundle
  defp decode_file_type(0x9), do: :dylib_stub
  defp decode_file_type(0xA), do: :dsym
  defp decode_file_type(0xB), do: :kext_bundle
  defp decode_file_type(_other), do: :unknown

  defp decode_arch(0x00000007), do: :i386
  defp decode_arch(0x01000007), do: :x86_64
  defp decode_arch(0x0000000C), do: :arm
  defp decode_arch(0x0100000C), do: :arm64
  defp decode_arch(0x00000012), do: :ppc
  defp decode_arch(0x01000012), do: :ppc64
  defp decode_arch(other), do: {:unknown, other}
end
