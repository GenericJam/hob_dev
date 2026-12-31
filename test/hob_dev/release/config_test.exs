defmodule HobDev.Release.ConfigTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import HobDev.Release.TestSupport, only: [one_line_text: 0]

  alias HobDev.Release.Config

  @moduletag :tmp_dir

  @known [:publisher, :categories, :linux, :macos, :windows]

  defp validate(options), do: Config.check(hob_dev: options)

  # A configuration with nothing wrong in it.
  defp valid do
    text = one_line_text()
    # One that says what is allowed: a macOS key, a number.
    usage =
      optional_map(%{"NSCameraUsageDescription" => text, "NSPhotosUsageDescription" => text})

    number = map({integer(1..99), integer(0..99)}, fn {major, minor} -> "#{major}.#{minor}" end)

    document_type =
      map({text, string(?a..?z, min_length: 1)}, fn {name, extension} ->
        %{name: name, extensions: [extension]}
      end)

    entitlement = one_of([boolean(), text, list_of(text, max_length: 2)])
    # Checked for being printable by the Linux packager only.
    maintainer = map(string(:alphanumeric, min_length: 1), &"#{&1} <#{&1}@example.com>")

    system = %{
      linux: optional_map(%{maintainer: maintainer, max_glibc: number}),
      macos:
        optional_map(%{
          build_version: number,
          document_types: list_of(document_type, max_length: 2),
          entitlements: map_of(string(?a..?z, min_length: 1), entitlement, max_length: 2),
          minimum_system_version: number,
          notary_profile: text,
          signing_identity: text,
          usage_descriptions: usage
        }),
      windows:
        optional_map(%{
          rcedit: text,
          scope: member_of([:user, :machine]),
          sign: map(text, &[&1, "{file}"])
        })
    }

    gen all(
          publisher <- text,
          categories <- list_of(string(?a..?z, min_length: 1), max_length: 3),
          systems <- fixed_map(system)
        ) do
      systems = for {name, options} <- systems, do: {name, Keyword.new(options)}
      [publisher: publisher, categories: categories] ++ systems
    end
  end

  property "a configuration without mistakes comes back as it was written" do
    check all(options <- valid()) do
      assert validate(options) == {options, []}
    end
  end

  property "whatever is in the file, only known options come back, and each unknown one is named" do
    name = one_of([member_of(@known), atom(:alphanumeric)])

    check all(options <- list_of({name, term()}, max_length: 6), systems <- list_of(name)) do
      nested = for system <- systems, do: {system, options}
      {found, problems} = validate(options ++ nested)

      assert Keyword.keys(found) -- (@known ++ Keyword.keys(options ++ nested)) == []

      for {name, _value} <- options ++ nested, name not in @known do
        refute Keyword.has_key?(found, name)
        start = "hob.exs has an unknown option #{inspect(name)} under config :hob_dev."
        assert sentence = Enum.find(problems, &String.starts_with?(&1, start))
        assert sentence =~ "publisher, categories, linux, macos, windows"
      end
    end
  end

  property "a value under an unknown name, or of the wrong type, is not repeated" do
    check all(
            secret <- string(:alphanumeric, min_length: 12),
            place <- member_of([[], [:linux], [:macos], [:windows]]),
            {name, value} <-
              member_of([
                {:password, & &1},
                {:publisher, &[&1]},
                {:sign, & &1},
                {:scope, & &1},
                {:document_types, &[%{name: "Note", extensions: ["note"], password: &1}]}
              ])
          ) do
      options =
        List.foldr(place, [{name, value.(secret)}], fn system, inner -> [{system, inner}] end)

      {_options, problems} = validate(options)
      refute Enum.empty?(problems)
      refute Enum.any?(problems, &(&1 =~ secret))
    end
  end

  test "a misspelled option under a system is named, with the ones that exist" do
    assert {[publisher: "Me", linux: [max_glibc: "2.35"]], [sentence]} =
             validate(publisher: "Me", linux: [maxglibc: "2.31", max_glibc: "2.35"])

    assert sentence ==
             "hob.exs has an unknown option :maxglibc under linux. " <>
               "The options there are maintainer, max_glibc."
  end

  test "options for something other than hob_dev are refused" do
    assert {_options, [sentence]} =
             Config.check(hobdev: [linux: []], hob_dev: [publisher: "Me"])

    assert sentence =~ "`config :hobdev`, which nothing reads"
  end

  test "an option that is nil isn't set, and the publisher has to be" do
    assert validate(publisher: "Me", macos: [signing_identity: nil]) ==
             {[publisher: "Me", macos: []], []}

    for options <- [[], [publisher: nil]] do
      assert {[], [sentence]} = validate(options)
      assert sentence =~ "names no publisher"
    end

    # Reported as wrong, and not also as missing.
    assert {[], ["hob.exs: publisher under config :hob_dev must be text."]} =
             validate(publisher: :me)
  end

  test "every system's values are checked, by its packager, on whatever system this is" do
    assert {_options, problems} =
             validate(
               publisher: "Me",
               linux: [max_glibc: "new", maintainer: "a\nb"],
               macos: [
                 build_version: "rc1",
                 usage_descriptions: %{"Camera" => "x"},
                 document_types: [%{name: "Note", extension: "note"}]
               ],
               windows: [sign: ["signtool", "/p", "secret"]]
             )

    assert [maintainer, glibc, build, usage, document, sign] = problems
    assert maintainer =~ "linux: maintainer must be one line"
    assert glibc =~ "linux: max_glibc must be a version such as 2.35"
    assert build =~ "macos: build_version must be"
    assert usage =~ ~s(macos: Apple has no usage description called "Camera")
    assert document =~ "macos: A document type needs a :name, and :extensions or :content_types"
    assert sign =~ "windows: The signing command has no {file}"
    refute sign =~ "secret"
  end

  describe "read/1" do
    test "reads the file with Config, so it can ask the environment", %{tmp_dir: dir} do
      path = Path.join(dir, "hob.exs")

      File.write!(path, """
      import Config
      config :hob_dev, publisher: "Me", linux: [max_glibc: "2.35"]
      config :hob_dev, macos: [signing_identity: System.get_env("NOT_SET_ANYWHERE")]
      """)

      assert Config.read(path) ==
               {[publisher: "Me", linux: [max_glibc: "2.35"], macos: []], []}
    end

    test "says what to write when there is no file", %{tmp_dir: dir} do
      assert {[], [sentence]} = Config.read(Path.join(dir, "hob.exs"))
      assert sentence =~ "There is no hob.exs"
      assert sentence =~ ~s(config :hob_dev, publisher: "Your name")
    end

    # Each of these has the password in Elixir's own message, or in what Elixir prints beside it.
    @mistakes [
      ~S|config :hob_dev, publisher: "a" "hunter2"|,
      ~S|config :hob_dev, publisher: "hunter2|,
      ~S|config :hob_dev, publisher: "hunter2")|,
      ~S|config :hob_dev, publisher: hunter2|,
      ~S|config :hob_dev, publisher: hunter2("x")|,
      ~S|config :hob_dev, publisher: ~D[hunter2]|,
      ~S|config :hob_dev, "hunter2"|,
      ~S|config :hob_dev, ["hunter2"]|,
      ~S|config :hob_dev, publisher: %{password: "hunter2"}.publisher|,
      ~S|{:ok, _password} = "hunter2"|,
      ~S|File.read!("hunter2")|,
      ~S|Sytem.put_env("PASSWORD", "hunter2")|
    ]

    test "a mistake is a problem with its file and line, and never what is there", context do
      path = Path.join(context.tmp_dir, "hob.exs")
      other = Path.join(context.tmp_dir, "other.exs")

      for mistake <- @mistakes do
        File.write!(path, "import Config\n" <> mistake)
        {sentence, printed} = read_mistake(path)
        assert sentence =~ "in hob.exs, line 2.", mistake
        refute sentence <> printed =~ "hunter2"

        File.write!(path, ~s|import Config\nimport_config "other.exs"|)
        File.write!(other, "import Config\n\n" <> mistake)
        {sentence, printed} = read_mistake(path)
        # Of a macro that raises while it is expanded, Elixir keeps only the line of the import.
        place = if mistake =~ "~D", do: "in hob.exs, line 2.", else: "in other.exs, line 3."
        assert sentence =~ place, mistake
        refute sentence <> printed =~ "hunter2"
      end
    end

    test "a byte that isn't text is a problem too, though Elixir doesn't say where", context do
      path = Path.join(context.tmp_dir, "hob.exs")
      File.write!(path, ["import Config\nconfig :hob_dev, publisher: \"", 0xFF, ?"])

      assert {"hob.exs can't be read: UnicodeConversionError in " <> _place, ""} =
               read_mistake(path)
    end

    defp read_mistake(path) do
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        assert {[], [sentence]} = Config.read(path)
        sentence
      end)
    end

    test "what the author wrote for people is passed on, and so is a variable's name", context do
      path = Path.join(context.tmp_dir, "hob.exs")

      for {line, said} <- [
            {~S|System.fetch_env!("NOT_SET_ANYWHERE")|,
             "the environment has no NOT_SET_ANYWHERE"},
            {~S|raise "Set the publisher first"|, "Set the publisher first"}
          ] do
        File.write!(path, "import Config\n" <> line)
        assert {[], [sentence]} = Config.read(path)
        assert sentence =~ said and sentence =~ "in hob.exs, line 2."
      end
    end

    test "config_env() is the environment the release is built for", %{tmp_dir: dir} do
      path = Path.join(dir, "hob.exs")
      File.write!(path, "import Config\nconfig :hob_dev, publisher: to_string(config_env())")
      assert {[publisher: "prod"], []} = Config.read(path)
    end
  end
end
