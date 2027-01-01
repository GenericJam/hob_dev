defmodule HobDev.Release.MachOTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import HobDev.Release.TestSupport
  import HobDev.TestSupport.Files, only: [no_links: 0]

  alias HobDev.Release.MachO

  @moduletag :tmp_dir

  defp thin_file do
    gen all(
          type <- member_of([:executable, :dylib, :bundle]),
          arch <- member_of([:x86_64, :arm64, :i386]),
          bits <- member_of([32, 64]),
          endian <- member_of([:little, :big]),
          rest <- binary(max_length: 40)
        ) do
      {%{file_type: type, arches: [arch]}, thin(type, arch, bits, endian) <> rest}
    end
  end

  property "reads the type and architecture of every thin header" do
    check all({info, bytes} <- thin_file()) do
      assert MachO.parse(bytes) == {:ok, info}
      assert MachO.signable?(info)
    end
  end

  property "reads every slice of a universal file" do
    check all(
            slices <- list_of(thin_file(), min_length: 1, max_length: 4),
            bits <- member_of([32, 64])
          ) do
      {infos, files} = Enum.unzip(slices)

      assert MachO.parse(universal(files, bits)) ==
               {:ok, %{file_type: hd(infos).file_type, arches: Enum.flat_map(infos, & &1.arches)}}
    end
  end

  property "refuses slices that overlap, sit on the table or run past the end" do
    check all(
            files <- list_of(map(thin_file(), &elem(&1, 1)), min_length: 2, max_length: 4),
            bits <- member_of([32, 64]),
            place <- integer(0..(length(files) - 1)),
            damage <- member_of([:onto_neighbour, :onto_table, :past_end, :huge, :too_small])
          ) do
      move = fn places ->
        {offset, size} = Enum.at(places, place)
        {neighbour, _size} = Enum.at(places, rem(place + 1, length(places)))
        last = Integer.pow(2, bits) - 1

        List.replace_at(
          places,
          place,
          case damage do
            :onto_neighbour -> {neighbour, size}
            :onto_table -> {8, size}
            :past_end -> {offset, size + 1000}
            :huge -> {last, last}
            :too_small -> {offset, 27}
          end
        )
      end

      assert MachO.parse(universal(files, bits, move)) == :not_mach_o
    end
  end

  property "refuses a universal file when any slice isn't Mach-O" do
    check all(
            files <- list_of(map(thin_file(), &elem(&1, 1)), max_length: 3),
            # An archive, as in a universal static library, or a universal file in another.
            other <-
              member_of(["!<arch>\n" <> String.duplicate("x", 60), universal([thin(:dylib)])]),
            place <- integer(0..length(files)),
            bits <- member_of([32, 64])
          ) do
      assert MachO.parse(universal(List.insert_at(files, place, other), bits)) == :not_mach_o
    end
  end

  property "a universal file with changed bytes is read without raising, the same from a file", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "file")

    check all(
            files <- list_of(map(thin_file(), &elem(&1, 1)), min_length: 1, max_length: 3),
            bits <- member_of([32, 64]),
            changed <- binary(max_length: 4),
            place <- integer(0..200)
          ) do
      bytes = universal(files, bits)
      place = rem(place, byte_size(bytes) - byte_size(changed))

      <<before::binary-size(^place), _old::binary-size(byte_size(^changed)), rest::binary>> =
        bytes

      bytes = before <> changed <> rest
      File.write!(path, bytes)
      result = MachO.parse(bytes)

      assert result == :not_mach_o or match?({:ok, %{arches: [_ | _]}}, result)
      assert MachO.inspect_file(path) == result
    end
  end

  property "any bytes after any magic are read without raising, the same from a file", %{
    tmp_dir: dir
  } do
    magic =
      member_of([
        <<0xFEEDFACF::little-32>>,
        <<0xFEEDFACE::32>>,
        <<0xCAFEBABE::32, 1::32>>,
        <<0xCAFEBABE::32, 2::32>>,
        <<0xCAFEBABF::32, 1::32>>,
        <<>>
      ])

    path = Path.join(dir, "file")

    check all(start <- magic, rest <- binary(max_length: 120)) do
      bytes = start <> rest
      File.write!(path, bytes)
      result = MachO.parse(bytes)

      assert result == :not_mach_o or match?({:ok, %{arches: [_ | _]}}, result)
      assert MachO.inspect_file(path) == result
    end
  end

  test "a header cut short is not a Mach-O file" do
    for bits <- [32, 64], endian <- [:little, :big] do
      bytes = thin(:dylib, :arm64, bits, endian)
      assert MachO.parse(binary_part(bytes, 0, 27)) == :not_mach_o
    end
  end

  test "tells a Java class file from a universal one by its version number" do
    # What a class file's constant pool holds is up to its author, slices included.
    slices = List.duplicate(thin(:dylib), 45)

    assert <<0xCAFEBABE::32, 0::16, 45::16, _rest::binary>> = universal(slices)
    assert MachO.parse(universal(slices)) == :not_mach_o
    assert {:ok, %{file_type: :dylib}} = MachO.parse(universal(tl(slices)))
  end

  test "a universal file is Mach-O only if all of it is" do
    archive = "!<arch>\n" <> String.duplicate("x", 60)
    assert MachO.parse(universal([archive])) == :not_mach_o
    assert MachO.parse(universal([thin(:dylib), archive])) == :not_mach_o
  end

  test "object files and debug symbols are Mach-O but not signed" do
    for type <- [:object, :dsym] do
      assert {:ok, info} = MachO.parse(thin(type))
      refute MachO.signable?(info)
    end
  end

  @tag skip: no_links()
  test "a symlink is not the file it points to", %{tmp_dir: dir} do
    write_tree!(dir, %{"real" => thin(:dylib), "link" => {:link, "real"}})
    assert {:ok, _info} = MachO.inspect_file(Path.join(dir, "real"))
    assert MachO.inspect_file(Path.join(dir, "link")) == :not_mach_o
  end
end
