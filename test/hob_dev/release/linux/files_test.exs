defmodule HobDev.Release.Linux.FilesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  # Part of OTP, but no application of this project's.
  @compile {:no_warn_undefined, [:xmerl_scan, :xmerl_xpath]}

  import HobDev.ReleaseGenerators

  alias HobDev.Release.Linux.Files

  describe "check/1" do
    test "accepts an app with every field, and one with only the required ones" do
      assert Files.check(sample_app()) == :ok
      assert Files.check(sample_app(description: "", categories: [], homepage: nil)) == :ok
    end

    test "refuses what can't be written into a package, naming the field" do
      refused = [
        name: "",
        name: " ",
        name: "My\nNotes",
        publisher: "Example Co\nDepends: evil",
        description: "a\e[31mb",
        otp_app: "My-App",
        otp_app: "../evil",
        otp_app: "my_notes\n",
        otp_app: "a",
        identifier: "notes",
        identifier: "../com.example",
        identifier: "com.example.my notes",
        identifier: "com.example.notes\n",
        identifier: "com." <> String.duplicate("a", 240),
        version: "1.2",
        version: "1.2.0 beta",
        version: "1.2.0\n",
        categories: ["Office;Evil"],
        homepage: "javascript:alert(1)",
        homepage: "https://example.com/\nDepends: evil"
      ]

      for {field, value} <- refused do
        assert {:error, message} = Files.check(sample_app([{field, value}])),
               "accepted #{field}: #{inspect(value)}"

        assert message =~ ": #{field} must be"
      end
    end
  end

  describe "debian_version/1" do
    test "keeps a release, and marks what comes before one" do
      assert Files.debian_version("1.2.0") == "1.2.0"
      assert Files.debian_version("1.2.0-rc.1") == "1.2.0~rc.1"
    end

    test "leaves no hyphen, which would start a package revision" do
      assert Files.debian_version("1.2.0-pre-release-2") == "1.2.0~pre.release.2"
      assert Files.debian_version("1.2.0+build-5") == "1.2.0+build.5"
      assert Files.debian_version("1.2.0-rc.1+build-5") == "1.2.0~rc.1+build.5"
    end
  end

  describe "desktop_entry/1" do
    test "names the window's class and starts the installed program" do
      assert Files.desktop_entry(sample_app()) == """
             [Desktop Entry]
             Type=Application
             Name=My Notes
             Comment=Keeps short notes.
             Exec=/usr/bin/my_notes
             Icon=com.example.my-notes
             Terminal=false
             Categories=Office;
             StartupNotify=true
             StartupWMClass=com.example.my-notes
             """
    end

    test "an app without categories or description still has both" do
      entry = Files.desktop_entry(sample_app(categories: [], description: ""))

      assert entry =~ "\nCategories=Utility;\n"
      assert entry =~ "\nComment=My Notes\n"
    end

    property "whatever the name and description are, they read back and add no lines" do
      check all(name <- line(), description <- text()) do
        app = sample_app(name: name, description: description)
        assert Files.check(app) == :ok
        assert ["[Desktop Entry]" | lines] = lines(Files.desktop_entry(app))
        pairs = Enum.map(lines, &List.to_tuple(String.split(&1, "=", parts: 2)))

        assert Enum.map(pairs, &elem(&1, 0)) ==
                 ~w(Type Name Comment Exec Icon Terminal Categories StartupNotify StartupWMClass)

        values = Map.new(pairs)
        assert unescape(values["Name"]) == String.trim(name)
        assert unescape(values["Comment"]) in [String.trim(name) | squished_lines(description)]
        assert values["StartupWMClass"] == app.identifier
      end
    end
  end

  describe "metainfo_xml/2" do
    test "names the desktop entry, the release and the homepage" do
      xml =
        Files.metainfo_xml(sample_app(homepage: "https://example.com/?a=1&b=2"), ~D[2026-12-30])

      assert xml =~ "<id>com.example.my-notes</id>"
      assert xml =~ ~s(<launchable type="desktop-id">com.example.my-notes.desktop</launchable>)
      assert xml =~ ~s(<release version="1.2.0-rc.1" date="2026-12-30"/>)
      assert xml =~ ~s(<url type="homepage">https://example.com/?a=1&amp;b=2</url>)
    end

    test "an app without homepage has no address" do
      refute Files.metainfo_xml(sample_app(homepage: nil), ~D[2026-12-30]) =~ "<url"
    end

    property "an XML parser reads back the name, the publisher and every word described" do
      Mix.ensure_application!(:xmerl)

      check all(name <- line(), publisher <- line(), description <- text()) do
        app = sample_app(name: name, publisher: publisher, description: description)
        xml = Files.metainfo_xml(app, ~D[2026-12-30])
        {document, []} = xml |> :binary.bin_to_list() |> :xmerl_scan.string(quiet: true)

        assert xml_texts(document, ~c"/component/name") == [String.trim(name)]
        assert xml_texts(document, ~c"/component/developer_name") == [String.trim(publisher)]

        described =
          Enum.join(
            xml_texts(document, ~c"/component/summary") ++
              xml_texts(document, ~c"/component/description/p"),
            " "
          )

        assert String.split(description) -- String.split(described) == []
      end
    end
  end

  describe "control/2" do
    @fields %{
      arch: "amd64",
      depends: "libc6",
      installed_kb: 12,
      maintainer: "Me <me@example.com>"
    }

    test "holds the fields and the described paragraphs" do
      app = sample_app(description: "Keeps notes.\n\nOn this\ncomputer.\n\nNo account.")

      assert Files.control(app, @fields) == """
             Package: my-notes
             Version: 1.2.0~rc.1
             Architecture: amd64
             Maintainer: Me <me@example.com>
             Installed-Size: 12
             Depends: libc6
             Recommends: libvulkan1, mesa-vulkan-drivers
             Section: utils
             Priority: optional
             Homepage: https://example.com/my-notes
             Description: Keeps notes.
              On this computer.
              .
              No account.
             """
    end

    test "without homepage or description, leaves the one out and names the app in the other" do
      control = Files.control(sample_app(homepage: nil, description: ""), @fields)

      refute control =~ "Homepage"
      assert control =~ "\nDescription: My Notes\n"
    end

    property "whatever the description is, it stays inside its field" do
      check all(description <- text(), maintainer <- line()) do
        app = sample_app(description: description)
        control = Files.control(app, %{@fields | maintainer: maintainer})

        {fields, body} =
          control |> lines() |> Enum.split_while(&(not String.starts_with?(&1, "Description: ")))

        assert Enum.map(fields, &hd(String.split(&1, ":"))) ==
                 ~w(Package Version Architecture Maintainer Installed-Size Depends Recommends) ++
                   ~w(Section Priority Homepage)

        assert Enum.at(fields, 3) == "Maintainer: " <> String.trim(maintainer)
        assert Enum.all?(tl(body), &(&1 =~ ~r/\A \S/))
      end
    end
  end

  test "the scripts hold the name as text, not as commands" do
    app = sample_app(name: ~S[Tom's "$(id)" `id` \ Notes])
    quoted = ~S|name='Tom'\''s "$(id)" `id` \ Notes'|

    for script <- [Files.install_script(app), Files.uninstall_script(app)] do
      assert quoted in lines(script)
      assert [_before, _after] = String.split(script, "(id)")
    end
  end

  defp lines(text), do: text |> String.trim_trailing("\n") |> String.split("\n")

  defp unescape(value), do: String.replace(value, "\\\\", "\\")

  defp squished_lines(text) do
    for line <- String.split(text, "\n"), do: line |> String.split() |> Enum.join(" ")
  end

  # The text of each element that `path` finds, from xmerl's element and text records.
  defp xml_texts(document, path) do
    for element <- :xmerl_xpath.string(path, document) do
      Enum.map_join(elem(element, 8), &(&1 |> elem(4) |> List.to_string()))
    end
  end
end
