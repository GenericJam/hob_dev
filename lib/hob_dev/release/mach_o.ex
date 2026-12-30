defmodule HobDev.Release.MachO do
  @moduledoc """
  Tells Mach-O files, thin and universal, from everything else by their headers.

  Names don't help: a release holds programs without an extension, `.so` files that are Mach-O
  bundles, and `.node` or versioned `.dylib` files from other tools. Every one of them has to be
  signed, or Apple's notary service refuses the app.
  """

  @type file_type :: :executable | :dylib | :bundle | {:other, non_neg_integer()}
  @type arch :: :x86_64 | :arm64 | :i386 | {:other, non_neg_integer()}

  @typedoc "`arches` has one entry for a thin file and one per slice for a universal one."
  @type info :: %{file_type: file_type(), arches: [arch(), ...]}

  # A Java class file also starts with 0xCAFEBABE, followed by its version where a universal file
  # has its slice count. Class file major versions start at 45.
  @first_java_version 45

  # The 32-bit header; the 64-bit one adds four reserved bytes.
  @header_size 28

  @doc """
  What the Mach-O file in `bytes` is. Anything else, or a damaged header, is `:not_mach_o`.
  """
  @spec parse(binary()) :: {:ok, info()} | :not_mach_o
  def parse(bytes) when is_binary(bytes) do
    size = byte_size(bytes)

    parse(size, fn offset, count ->
      binary_part(bytes, offset, min(count, size - offset))
    end)
  end

  @doc """
  `parse/1` for a file, reading only its headers. A symlink is `:not_mach_o`: what it points to is
  a file of its own.
  """
  @spec inspect_file(Path.t()) :: {:ok, info()} | :not_mach_o
  def inspect_file(path) do
    case File.lstat!(path) do
      %File.Stat{type: :regular, size: size} ->
        File.open!(path, [:read, :raw, :binary], fn file -> parse(size, &read!(file, &1, &2)) end)

      _other ->
        :not_mach_o
    end
  end

  @doc "Whether `codesign` has to sign it: programs, libraries and plug-ins, not object files."
  @spec signable?(info()) :: boolean()
  def signable?(%{file_type: file_type}), do: file_type in [:executable, :dylib, :bundle]

  defp read!(file, offset, count) do
    case :file.pread(file, offset, count) do
      {:ok, bytes} -> bytes
      # The file shrank after its size was read.
      :eof -> <<>>
    end
  end

  # `read` is only asked for offsets below `size`, and may return fewer bytes than asked for.
  defp parse(size, _read) when size < @header_size, do: :not_mach_o

  defp parse(size, read) do
    case read.(0, @header_size) do
      <<0xCAFEBABE::32, count::32, _rest::binary>> -> universal(count, 32, size, read)
      <<0xCAFEBABF::32, count::32, _rest::binary>> -> universal(count, 64, size, read)
      header -> thin(header)
    end
  end

  defp thin(<<0xFEEDFACF::little-32, rest::binary>>), do: little(rest)
  defp thin(<<0xFEEDFACE::little-32, rest::binary>>), do: little(rest)
  defp thin(<<0xFEEDFACF::32, rest::binary>>), do: big(rest)
  defp thin(<<0xFEEDFACE::32, rest::binary>>), do: big(rest)
  defp thin(_header), do: :not_mach_o

  defp little(<<cpu::little-32, _subtype::32, type::little-32, _rest::binary-size(12)>>),
    do: {:ok, %{file_type: file_type(type), arches: [arch(cpu)]}}

  defp little(_truncated), do: :not_mach_o

  defp big(<<cpu::32, _subtype::32, type::32, _rest::binary-size(12)>>),
    do: {:ok, %{file_type: file_type(type), arches: [arch(cpu)]}}

  defp big(_truncated), do: :not_mach_o

  defp universal(count, bits, size, read) when count in 1..(@first_java_version - 1)//1 do
    entry_size = if bits == 64, do: 32, else: 20
    table_end = 8 + count * entry_size

    with true <- table_end < size,
         slices = slices(read.(8, count * entry_size), bits),
         true <- length(slices) == count and apart?(slices, table_end, size),
         [{:ok, first} | _rest] = infos <- Enum.map(slices, &slice(&1, read)),
         true <- Enum.all?(infos, &match?({:ok, _info}, &1)) do
      {:ok, %{first | arches: Enum.flat_map(infos, fn {:ok, info} -> info.arches end)}}
    else
      _no -> :not_mach_o
    end
  end

  defp universal(_count, _bits, _size, _read), do: :not_mach_o

  defp slices(table, 32) do
    for <<_cpu::32, _subtype::32, offset::32, size::32, _align::32 <- table>>, do: {offset, size}
  end

  defp slices(table, 64) do
    for <<_cpu::32, _subtype::32, offset::64, size::64, _align::32, _reserved::32 <- table>>,
      do: {offset, size}
  end

  defp apart?(slices, table_end, file_size) do
    slices
    |> Enum.sort()
    |> Enum.reduce_while(table_end, fn {offset, size}, free_from ->
      if offset >= free_from and size >= @header_size and offset + size <= file_size,
        do: {:cont, offset + size},
        else: {:halt, nil}
    end)
    |> is_integer()
  end

  # A universal static library has slices too, but they are archives.
  defp slice({offset, _size}, read), do: thin(read.(offset, @header_size))

  defp file_type(2), do: :executable
  defp file_type(6), do: :dylib
  defp file_type(8), do: :bundle
  defp file_type(other), do: {:other, other}

  defp arch(0x01000007), do: :x86_64
  defp arch(0x0100000C), do: :arm64
  defp arch(7), do: :i386
  defp arch(other), do: {:other, other}
end
