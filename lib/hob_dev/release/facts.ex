defmodule HobDev.Release.Facts do
  @moduledoc """
  Puts together what the packagers have to know of an app, each fact from the one place that has
  it: name and identifier from the app's identity, the version, description and homepage from
  `mix.exs`, the rest from `hob.exs`.
  """

  alias HobDev.Release
  alias HobDev.Release.{App, Icons, Linux, MacOS, Windows}

  @origins %{
    name: "It is the name in identity/0.",
    identifier: "It is the id in identity/0.",
    publisher: "It is in hob.exs.",
    categories: "They are in hob.exs.",
    otp_app: "It is the name of the app in mix.exs.",
    version: "It is in mix.exs.",
    description: "It is in mix.exs.",
    homepage: "It is homepage_url in mix.exs."
  }

  # Accepted by every packager, so that a missing fact is reported once and not also as invalid.
  @stand_ins %{
    name: "App",
    otp_app: "app",
    version: "1.0.0",
    identifier: "com.example.app",
    publisher: "Publisher"
  }

  @doc """
  The app, and everything that is wrong with it for `system`'s packages, as sentences. As long as
  there are any, the app isn't to be packaged: a missing fact has a stand-in.

  `project` is `Mix.Project.config/0`, `identity` what the app says it is or why that isn't known,
  and `settings` the options from `HobDev.Release.Config.read/1`, which reports a missing publisher.
  """
  @spec gather(
          Release.system(),
          keyword(),
          {:ok, %{id: String.t(), name: String.t()}} | {:error, String.t()},
          keyword()
        ) :: {App.t(), [String.t()]}
  def gather(system, project, identity, settings) do
    {identity, identity_problems} =
      case identity do
        {:ok, identity} ->
          {%{name: identity.name, identifier: identity.id}, placeholder_problems(identity.id)}

        {:error, sentence} ->
          {%{}, [sentence]}
      end

    {otp_app, otp_app_problems} = otp_app(Atom.to_string(project[:app]))
    {texts, text_problems} = texts(project)

    facts =
      @stand_ins
      |> Map.merge(identity)
      |> Map.merge(otp_app)
      |> Map.merge(texts)
      |> Map.merge(Map.new(Keyword.take(settings, [:publisher, :categories])))

    app =
      struct!(
        %App{
          name: nil,
          otp_app: nil,
          version: nil,
          identifier: nil,
          publisher: nil,
          release_dir: "",
          icons_dir: Path.expand(Icons.folder())
        },
        facts
      )

    refused =
      for {field, sentence} <- refused(system, app),
          do: "#{String.trim_trailing(sentence, ".")}. #{@origins[field]}"

    {app,
     identity_problems ++
       otp_app_problems ++
       text_problems ++ refused ++ release_problems(project) ++ dependency_problems(project)}
  end

  @doc "What `app` lacks and can be made without, as sentences."
  @spec warnings(App.t()) :: [String.t()]
  def warnings(%App{} = app) do
    if app.description =~ ~r/\S/,
      do: [],
      else: [
        "The app has no description, and the packages will show its name instead. Add " <>
          "description: \"...\" to project in mix.exs."
      ]
  end

  # What `mix hob.new` writes, for the author to replace. Somebody else's app can have the same.
  defp placeholder_problems(id) do
    if id |> String.downcase() |> String.starts_with?(["com.example.", "com.example-"]),
      do: [
        "The id #{id} is a placeholder. Choose one under a domain of yours, such as " <>
          "org.my-domain.my-app, before the first release: by its id a system knows which installed " <>
          "app a package replaces and where the app's data is, so it can't be changed later. " <>
          @origins.identifier
      ],
      else: []
  end

  defp refused(:linux, app), do: Linux.Files.problems(app)
  defp refused(:macos, app), do: MacOS.problems(app)
  defp refused(:windows, app), do: Windows.Files.problems(app)

  # Here and not only in the packagers, some of which ask for more: folders are named after it, and
  # Mix lets an app be called "../notes".
  defp otp_app(name) do
    if name =~ ~r/\A[a-z][a-z0-9_]*\z/,
      do: {%{otp_app: name}, []},
      else:
        {%{},
         [
           "The app's name must be lowercase letters, digits and underscores, starting with a " <>
             "letter, not #{inspect(name)}. #{@origins.otp_app}"
         ]}
  end

  defp texts(project) do
    given = [
      version: project[:version],
      description: project[:description],
      homepage: project[:homepage_url]
    ]

    texts = for {field, text} when is_binary(text) <- given, into: %{}, do: {field, text}

    wrong =
      for {field, value} <- given,
          not is_binary(value) and value != nil,
          do: "The #{field} must be text. #{@origins[field]}"

    missing = if project[:version] == nil, do: ["mix.exs has no version."], else: []
    {texts, missing ++ wrong}
  end

  # The packages are made from the release that is named after the app.
  defp release_problems(project) do
    releases = project[:releases] || []

    case Keyword.fetch(releases, project[:app]) do
      {:ok, options} ->
        options = if is_function(options, 0), do: options.(), else: options

        if options[:include_erts] == false,
          do: ["The release in mix.exs has include_erts: false, but people don't have Erlang."],
          else: []

      :error when releases == [] ->
        []

      :error ->
        [
          "mix.exs has releases, but none called #{project[:app]}, after the app. " <>
            "That is the one mix hob.release builds."
        ]
    end
  end

  defp dependency_problems(project) do
    for dependency <- project[:deps] || [],
        elem(dependency, 0) == :hob_dev,
        only = dependency |> Tuple.to_list() |> List.last() |> only(),
        only == [] or :prod in only do
      "hob_dev is for development only, and mix.exs has it in production too. " <>
        "Give it only: :dev, runtime: false."
    end
  end

  defp only(options) when is_list(options), do: List.wrap(options[:only])
  defp only(_requirement), do: []
end
