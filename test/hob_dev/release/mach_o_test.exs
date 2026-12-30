defmodule HobDev.Release.MachOTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Release.MachO
  alias HobDev.Release.TestSupport

  describe "parse_header/1" do
    test "parses 64-bit little-endian executable, dylib and bundle headers" do
      for file_type <- [:executable, :dylib, :bundle] do
        bytes = TestSupport.thin_header(64, :little, :arm64, file_type)

        assert {:ok,
                %{
                  format: :mach_o,
                  bits: 64,
                  endian: :little,
                  file_type: ^file_type,
                  arches: [:arm64]
                }} = MachO.parse_header(bytes)
      end
    end

    test "parses 64-bit big-endian and 32-bit headers" do
      be64 = TestSupport.thin_header(64, :big, :x86_64, :dylib)
      le32 = TestSupport.thin_header(32, :little, :i386, :executable)

      assert {:ok, %{bits: 64, endian: :big, file_type: :dylib, arches: [:x86_64]}} =
               MachO.parse_header(be64)

      assert {:ok, %{bits: 32, endian: :little, file_type: :executable, arches: [:i386]}} =
               MachO.parse_header(le32)
    end

    test "parses fat 32-bit and fat 64-bit universal headers with and without slice bytes" do
      header_only = TestSupport.fat_header([:x86_64, :arm64], nil, 32)
      with_slice = TestSupport.fat_header([:x86_64, :arm64], :dylib, 32)
      fat64 = TestSupport.fat_header([:arm64], :executable, 64)

      assert {:ok, %{format: :fat, file_type: nil, arches: [:x86_64, :arm64]}} =
               MachO.parse_header(header_only)

      assert {:ok, %{format: :fat, file_type: :dylib, arches: [:x86_64, :arm64]}} =
               MachO.parse_header(with_slice)

      assert {:ok, %{format: :fat, file_type: :executable, arches: [:arm64]}} =
               MachO.parse_header(fat64)
    end

    test "rejects truncated Mach-O headers, ELF binaries and Java class files" do
      java_class = <<0xCA, 0xFE, 0xBA, 0xBE, 0::big-16, 65::big-16, 0::size(256)>>
      elf = <<0x7F, ?E, ?L, ?F, 2, 1, 1, 0, 0::size(256)>>
      truncated = <<0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0x00, 0x00, 0x01>>

      assert MachO.parse_header(java_class) == :not_mach_o
      assert MachO.parse_header(elf) == :not_mach_o
      assert MachO.parse_header(truncated) == :not_mach_o
    end

    test "distinguishes signable types from object and core files" do
      assert MachO.signable?(%{format: :mach_o, file_type: :executable})
      assert MachO.signable?(%{format: :mach_o, file_type: :dylib})
      assert MachO.signable?(%{format: :mach_o, file_type: :bundle})
      assert MachO.signable?(%{format: :fat, file_type: nil})
      refute MachO.signable?(%{format: :mach_o, file_type: :object})
      refute MachO.signable?(%{format: :mach_o, file_type: :core})
    end

    property "any binary returns {:ok, info} or :not_mach_o and never raises" do
      check all(bytes <- StreamData.binary(max_length: 128)) do
        result = MachO.parse_header(bytes)

        assert result == :not_mach_o or
                 match?({:ok, %{format: _, file_type: _, arches: _}}, result)
      end
    end

    property "arbitrary binaries prefixed with a Mach-O or fat magic never raise" do
      magics = [
        <<0xCF, 0xFA, 0xED, 0xFE>>,
        <<0xFE, 0xED, 0xFA, 0xCF>>,
        <<0xCE, 0xFA, 0xED, 0xFE>>,
        <<0xFE, 0xED, 0xFA, 0xCE>>,
        <<0xCA, 0xFE, 0xBA, 0xBE>>,
        <<0xCA, 0xFE, 0xBA, 0xBF>>
      ]

      check all(
              magic <- StreamData.member_of(magics),
              tail <- StreamData.binary(max_length: 128)
            ) do
        result = MachO.parse_header(magic <> tail)
        assert result == :not_mach_o or match?({:ok, %{format: _}}, result)
      end
    end
  end

  describe "inspect_file/1" do
    setup do
      dir =
        Path.join(System.tmp_dir!(), "hob_mach_o_test_#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      %{dir: dir}
    end

    test "reads thin and fat Mach-O files from disk and skips symlinks", %{dir: dir} do
      dylib = Path.join(dir, "libdemo.dylib")
      fat = Path.join(dir, "universal")
      link = Path.join(dir, "link.dylib")

      File.write!(dylib, TestSupport.thin_header(64, :little, :arm64, :dylib))
      File.write!(fat, TestSupport.fat_header([:x86_64, :arm64], :executable))
      File.ln_s!(dylib, link)

      assert {:ok, %{format: :mach_o, file_type: :dylib}} = MachO.inspect_file(dylib)

      assert {:ok, %{format: :fat, file_type: :executable, arches: [:x86_64, :arm64]}} =
               MachO.inspect_file(fat)

      assert MachO.inspect_file(link) == :not_mach_o
    end

    test "rejects a fat header whose slice offset extends past the file", %{dir: dir} do
      bad_fat = Path.join(dir, "bad_fat")
      File.write!(bad_fat, TestSupport.fat_header([:arm64], nil, 32))

      assert MachO.inspect_file(bad_fat) == :not_mach_o
    end
  end
end
