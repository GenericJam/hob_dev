defmodule HobDev.Release.Config do
  @moduledoc """
  Reads `hob.exs`, the file in an app's project that says what the packages need and no other file
  has: the publisher, menu categories, and options for each system. `docs/release.md` lists them.

  What the options mean is for the packagers to say. This module knows their names and types.
  """

  alias HobDev.Release.{Linux, MacOS, Windows}

  @options [
    publisher: :text,
    categories: :texts,
    linux: [maintainer: :text, max_glibc: :text],
    macos: [
      build_version: :text,
      document_types: :document_types,
      entitlements: :entitlements,
      minimum_system_version: :text,
      notary_profile: :text,
      signing_identity: :text,
      usage_descriptions: :text_map
    ],
    windows: [rcedit: :text, scope: :scope, sign: :command]
  ]

  @types %{
    text: "text",
    texts: ~s(a list of texts, such as ["one", "two"]),
    command: ~s(a program and its arguments as a list, such as ["signtool", "sign", "{file}"]),
    text_map: ~s(a map of texts, such as %{"NSCameraUsageDescription" => "Scans pages."}),
    document_types: ~s(a list of maps, such as [%{name: "Note", extensions: ["note"]}]),
    entitlements: ~s(a map, such as %{"com.apple.security.device.camera" => true}),
    scope: ":user or :machine"
  }

  @example ~s(config :hob_dev, publisher: "Your name")

  @doc """
  The options in the file at `path`, and what is wrong with it, as sentences. Every system's
  options are checked, whichever this one is. What is wrong is left out of the options.
  """
  @spec read(Path.t()) :: {keyword(), [String.t()]}
  def read(path) do
    if File.regular?(path) do
      case evaluate(path) do
        {:ok, config} -> check(config)
        {:error, sentence} -> {[], [sentence]}
      end
    else
      {[],
       [
         "There is no hob.exs beside mix.exs. It has to name at least the publisher, who people " <>
           "see as the app's maker:\n\n    import Config\n    #{@example}"
       ]}
    end
  end

  # What Elixir says of a mistake quotes the file, or the values in it, and somebody may have put a
  # password there. So this gives the place, and the author can ask Elixir for the rest.
  defp evaluate(path) do
    {result, diagnostics} =
      Code.with_diagnostics(fn ->
        try do
          # As the release is built, for a file that asks config_env().
          {:ok, Config.Reader.read!(path, env: :prod)}
        rescue
          # Any, because the file is a program of the author's and can raise anything.
          error -> {:error, error, __STACKTRACE__}
        end
      end)

    with {:error, error, stacktrace} <- result do
      {file, line} = place(error, diagnostics, stacktrace) || {path, nil}
      where = if line, do: ", line #{line}", else: ""

      {:error,
       "hob.exs can't be read: #{reason(error)} in #{Path.basename(file)}#{where}. Elixir says " <>
         "more, and quotes the file: elixir -e 'Config.Reader.read!(\"hob.exs\", env: :prod)'"}
    end
  end

  # The author wrote the first for people to read, and the second is the name of a variable.
  defp reason(%RuntimeError{message: message}), do: "#{message},"
  defp reason(%System.EnvError{env: name}), do: "the environment has no #{name}, asked for"
  defp reason(error), do: inspect(error.__struct__)

  defp place(%CompileError{}, diagnostics, _stacktrace) do
    Enum.find_value(diagnostics, fn
      %{severity: :error, file: file, position: {line, _column}} -> {file, line}
      %{severity: :error, file: file, position: line} -> {file, line}
      _warning -> nil
    end)
  end

  # The three ways in which a file isn't Elixir.
  defp place(%{file: file, line: line}, _diagnostics, _stacktrace), do: {file, line}

  # Of what was running, the innermost that is in a script: hob.exs, or a file it imports.
  defp place(_error, _diagnostics, stacktrace) do
    Enum.find_value(stacktrace, fn {_module, _function, _arity, location} ->
      file = to_string(location[:file])
      if Path.extname(file) == ".exs", do: {file, location[:line]}
    end)
  end

  @doc "As `read/1`, for a configuration that has been read. An option that is `nil` isn't set."
  @spec check(keyword()) :: {keyword(), [String.t()]}
  def check(config) do
    {hob_dev, others} = Keyword.pop(config, :hob_dev, [])

    strangers =
      for {app, _options} <- others do
        "hob.exs has `config #{inspect(app)}`, which nothing reads there. " <>
          "Everything in it goes under `config :hob_dev`."
      end

    {options, problems} = check_options(hob_dev, @options, "config :hob_dev")

    # One that is there and wrong has been reported.
    missing =
      if hob_dev[:publisher] == nil,
        do: ["hob.exs names no publisher, who people see as the app's maker: #{@example}"],
        else: []

    {options, strangers ++ missing ++ problems ++ packager_problems(options)}
  end

  defp check_options(given, known, place) do
    {options, problems} =
      given
      |> Enum.map(fn {name, value} -> check_option(name, value, known, place) end)
      |> Enum.unzip()

    {Enum.concat(options), Enum.concat(problems)}
  end

  # None of these repeats the value: somebody may have put a password there.
  defp check_option(name, value, known, place) do
    case Keyword.fetch(known, name) do
      :error ->
        {[],
         [
           "hob.exs has an unknown option #{inspect(name)} under #{place}. " <>
             "The options there are #{known |> Keyword.keys() |> Enum.join(", ")}."
         ]}

      {:ok, _type} when is_nil(value) ->
        {[], []}

      {:ok, nested} when is_list(nested) ->
        if Keyword.keyword?(value) do
          {options, problems} = check_options(value, nested, Atom.to_string(name))
          {[{name, options}], problems}
        else
          {[], ["hob.exs: #{name} must be a list of options, `#{name}: [option: value]`."]}
        end

      {:ok, type} ->
        if type?(type, value),
          do: {[{name, value}], []},
          else: {[], ["hob.exs: #{name} under #{place} must be #{@types[type]}."]}
    end
  end

  defp type?(:text, value), do: is_binary(value) and String.valid?(value) and value =~ ~r/\S/
  defp type?(:texts, value), do: list_of?(value, &type?(:text, &1))
  defp type?(:command, value), do: type?(:texts, value) and value != []
  defp type?(:text_map, value), do: map_of?(value, &type?(:text, &1))
  defp type?(:scope, value), do: value in [:user, :machine]

  defp type?(:entitlements, value),
    do: map_of?(value, &(is_boolean(&1) or type?(:text, &1) or type?(:texts, &1)))

  defp type?(:document_types, value) do
    list_of?(value, fn type ->
      is_map(type) and not is_struct(type) and
        Enum.all?(type, fn
          {name, value} when name in [:extensions, :content_types] -> type?(:texts, value)
          {name, value} when name in [:name, :role, :rank] -> type?(:text, value)
          # An unknown key, which the packager refuses.
          _other -> true
        end)
    end)
  end

  # A list may be improper, which Enum doesn't take.
  defp list_of?(value, member?),
    do: is_list(value) and not List.improper?(value) and Enum.all?(value, member?)

  defp map_of?(value, member?) do
    is_map(value) and not is_struct(value) and
      Enum.all?(value, fn {key, member} -> type?(:text, key) and member?.(member) end)
  end

  defp packager_problems(options) do
    for {name, find} <- [
          linux: &Linux.option_problems/1,
          macos: &MacOS.option_problems/1,
          windows: &Windows.option_problems/1
        ],
        sentence <- find.(options[name] || []),
        do: "hob.exs, #{name}: " <> sentence
  end
end
