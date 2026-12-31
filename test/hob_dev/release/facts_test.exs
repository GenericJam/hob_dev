defmodule HobDev.Release.FactsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Release.Facts

  @project [
    app: :my_notes,
    version: "1.2.0",
    description: "Keeps notes.",
    homepage_url: "https://example.com",
    deps: [{:hob, "~> 1.0"}, {:hob_dev, path: "../hob_dev", only: :dev, runtime: false}]
  ]
  @identity %{id: "org.example.my-notes", name: "My Notes"}
  @settings [publisher: "Example Co", categories: ["Office"], linux: [max_glibc: "2.35"]]

  # What is wrong for a system: where it is written, a value, and what the sentence says.
  @wrong %{
    linux: [
      {:project, :app, :"../notes", "The app's name must be lowercase letters"},
      {:identity, :name, "a\nb", "name must be one line"},
      {:identity, :id, "notes", "identifier must be a reverse-DNS name"},
      {:project, :version, "one", "version must be a semantic version"},
      {:project, :description, "\e", "description must be text"},
      {:project, :homepage_url, "ftp://example.com", "homepage must be"},
      {:settings, :publisher, " ", "publisher must be one line"},
      {:settings, :categories, ["No good"], "categories must be"}
    ],
    macos: [
      {:project, :app, :"../notes", "The app's name must be lowercase letters"},
      {:identity, :name, "epmd", "can't be called epmd"},
      {:identity, :id, "notes", "macOS takes an app identifier"},
      {:project, :version, "one", "version must be like 1.2.3"}
    ],
    windows: [
      {:project, :app, :"../notes", "The app's name must be lowercase letters"},
      {:identity, :name, "a\nb", "name must be one line"},
      {:identity, :id, "a b", "identifier must be"},
      {:project, :version, "1.2.99999", "version must be like 1.2.3"},
      {:project, :homepage_url, "ftp://example.com", "homepage must be"},
      {:settings, :publisher, " ", "publisher must be one line"}
    ]
  }

  defp gather(system, changes \\ []) do
    facts = %{identity: Map.to_list(@identity), project: @project, settings: @settings}

    %{identity: identity, project: project, settings: settings} =
      Enum.reduce(changes, facts, fn {place, name, value}, facts ->
        update_in(facts[place], &Keyword.put(&1, name, value))
      end)

    Facts.gather(system, project, {:ok, Map.new(identity)}, settings)
  end

  test "takes each fact from its place" do
    for system <- [:linux, :macos, :windows] do
      assert {app, []} = gather(system)

      assert %{
               name: "My Notes",
               identifier: "org.example.my-notes",
               otp_app: "my_notes",
               version: "1.2.0",
               description: "Keeps notes.",
               homepage: "https://example.com",
               publisher: "Example Co",
               categories: ["Office"]
             } = app
    end
  end

  property "all that is wrong is reported, however much of it there is, and nothing else" do
    check all(
            system <- member_of([:linux, :macos, :windows]),
            wrong <- @wrong[system] |> member_of() |> list_of() |> map(&Enum.uniq/1)
          ) do
      {_app, problems} =
        gather(system, for({place, name, value, _} <- wrong, do: {place, name, value}))

      assert length(problems) == length(wrong)
      for {_place, _name, _value, said} <- wrong, do: assert(Enum.any?(problems, &(&1 =~ said)))
    end
  end

  property "only a name that is one plain folder passes, on every system" do
    # Something that doesn't belong in a name, wherever it is, or a start that isn't a letter.
    plain = string([?a..?z, ?0..?9, ?_], max_length: 4)
    wrong = member_of(["/", "\\", ".", "..", "../", "-", " ", "\n", "A", "é"])

    name =
      one_of([
        map({plain, wrong, plain}, fn {first, wrong, last} -> first <> wrong <> last end),
        map({member_of(["1", "_", ""]), member_of(["", "1", "_"])}, &(elem(&1, 0) <> elem(&1, 1)))
      ])

    check all(
            name <- name,
            system <- member_of([:linux, :macos, :windows])
          ) do
      {app, problems} = gather(system, [{:project, :app, String.to_atom(name)}])
      assert [sentence] = problems
      assert sentence =~ "The app's name must be"
      assert app.otp_app == "app"
    end
  end

  property "a new project's id is refused on every system, and one that only looks like it isn't" do
    check all(
            system <- member_of([:linux, :macos, :windows]),
            separator <- member_of([".", "-"]),
            start <- member_of(["com.example", "Com.Example", "COM.EXAMPLE"]),
            rest <- string([?a..?z], min_length: 1, max_length: 8)
          ) do
      id = start <> separator <> rest
      assert {_app, [sentence]} = gather(system, [{:identity, :id, id}])
      assert sentence =~ "The id #{id} is a placeholder"
      assert sentence =~ "can't be changed later"
      assert sentence =~ "It is the id in identity/0."

      for id <- ["com.example" <> rest, "org." <> id, "com.examples" <> separator <> rest],
          do: assert({_app, []} = gather(system, [{:identity, :id, id}]))
    end
  end

  test "an app without a description gets a warning" do
    for {description, warnings} <- [{nil, 1}, {"", 1}, {" \n", 1}, {"Keeps notes.", 0}] do
      {app, []} = gather(:linux, [{:project, :description, description}])
      assert length(Facts.warnings(app)) == warnings
    end
  end

  test "says where a wrong fact is written" do
    {_app, problems} =
      gather(:linux, [
        {:identity, :id, "notes"},
        {:project, :version, "one"},
        {:settings, :publisher, " "}
      ])

    assert [publisher, identifier, version] = problems
    assert publisher =~ "It is in hob.exs."
    assert identifier =~ "It is the id in identity/0."
    assert version =~ "It is in mix.exs."
  end

  test "a missing fact is reported once, with the others that are wrong" do
    project = Keyword.merge(@project, version: nil, homepage_url: "none")

    assert {_app, ["No identity.", "mix.exs has no version.", homepage]} =
             Facts.gather(:linux, project, {:error, "No identity."}, @settings)

    assert homepage =~ "homepage must be an http or https address"
  end

  test "text that isn't text is a problem, not a crash" do
    assert {_app, ["The description must be text. It is in mix.exs."]} =
             gather(:linux, [{:project, :description, :notes}])
  end

  test "a release with another name, or without Erlang, isn't what gets packaged" do
    releases = &gather(:linux, [{:project, :releases, &1}])

    for fine <- [nil, [], [my_notes: []], [other: [], my_notes: fn -> [strip_beams: true] end]],
        do: assert({_app, []} = releases.(fine))

    assert {_app, [sentence]} = releases.(other: [])
    assert sentence =~ "none called my_notes"

    for options <- [[include_erts: false], fn -> [include_erts: false] end] do
      assert {_app, [sentence]} = releases.(my_notes: options)
      assert sentence =~ "include_erts: false"
    end
  end

  test "hob_dev has to stay out of production" do
    for {dependency, fine?} <- [
          {{:hob_dev, path: "..", only: :dev}, true},
          {{:hob_dev, path: "..", only: [:dev, :test]}, true},
          {{:hob_dev, "~> 1.0", only: :dev}, true},
          {{:hob_dev, path: "..", runtime: false}, false},
          {{:hob_dev, "~> 1.0"}, false},
          {{:hob_dev, path: "..", only: [:dev, :prod]}, false}
        ] do
      {_app, problems} = gather(:linux, [{:project, :deps, [dependency]}])
      assert Enum.empty?(problems) == fine?, inspect(dependency)
      assert Enum.all?(problems, &(&1 =~ "Give it only: :dev"))
    end
  end
end
