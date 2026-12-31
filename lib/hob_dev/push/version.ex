defmodule HobDev.Push.Version do
  @moduledoc """
  What has to be the same on both machines before a module is sent, and what else has to be, for a push
  to be all of the change.

  - The OTP release: code compiled for one may not load, or may misbehave, on another.
  - Elixir's major and minor version: compiled code calls functions inside Elixir that move
    between minor versions. A difference within a minor version is only pointed out.
  - The native library, when either side names one. Pushing modules can't change Rust code.
  - The app: the target may be running another one.

  Every dependency that only one of the two has, or that isn't the same, is told; none is taken for unimportant
  without a word. The modules are sent all the same.

  - Another one there, or none there and `mix.exs` differs: `missing`, so the push isn't complete.
  - None there and `mix.exs` is the same: a note. As a rule `mix.exs` asks for it on one system only. Why it
    does can't be read from outside, so the note leaves it to the person.
  - Only there: a note, because the modules from here don't need it.

  The operating system and processor are expected to differ and aren't compared.
  """

  @enforce_keys [:otp, :elixir]
  defstruct [:otp, :elixir, native: nil, app: nil, project: <<0::256>>, deps: %{}]

  @typedoc """
  `variant` is how the library was built, for example with or without the inspector, and
  `sources` a digest of the source it was built from.
  """
  @type native :: %{version: String.t(), variant: String.t(), sources: String.t()}

  @typedoc "`app`, `project` and `deps` are those of `HobDev.Push.Build`."
  @type t :: %__MODULE__{
          otp: String.t(),
          elixir: String.t(),
          native: native() | nil,
          app: String.t() | nil,
          project: <<_::256>>,
          deps: %{String.t() => <<_::256>>}
        }

  @doc "The versions this VM runs, with the native library the caller names, if any."
  @spec current(native() | nil) :: t()
  def current(native) do
    %__MODULE__{
      otp: List.to_string(:erlang.system_info(:otp_release)),
      elixir: System.version(),
      native: native
    }
  end

  @doc """
  Compares the target's versions with those of the machine that pushes. The texts are for the
  person pushing: what differs, and what to do about it.
  """
  @spec check(t(), t()) ::
          {:ok, notes :: [String.t()], missing :: [String.t()]}
          | {:error, problems :: [String.t(), ...]}
  def check(%__MODULE__{} = host, %__MODULE__{} = client) do
    {problems, notes} =
      [app(host.app, client.app), otp(host.otp, client.otp), elixir(host.elixir, client.elixir)]
      |> Enum.concat(native(host.native, client.native))
      |> Enum.reject(&(&1 == :same))
      |> Enum.split_with(&match?({:problem, _text}, &1))

    {missing, dependency_notes} =
      host |> dependencies(client) |> Enum.split_with(&match?({:missing, _text}, &1))

    if problems == [],
      do: {:ok, texts(notes ++ dependency_notes), texts(missing)},
      else: {:error, texts(problems)}
  end

  defp dependencies(host, client) do
    same_project? = host.project == client.project

    for name <- Enum.sort(Map.keys(Map.merge(host.deps, client.deps))),
        finding = dependency(name, host.deps[name], client.deps[name], same_project?),
        finding != :same,
        do: finding
  end

  defp dependency(_name, same, same, _same_project?), do: :same

  defp dependency(name, nil, _here, true) do
    {:note,
     "The target has no dependency #{name}, though mix.exs is the same there. It may be for another system, " <>
       "environment or variable only, or a dependency given as a path has come to need it. If the app needs " <>
       "it there, update the project on the target, run `mix deps.get` in it and start it again"}
  end

  defp dependency(name, nil, _here, false) do
    {:missing,
     "The target has no dependency #{name}, and its mix.exs is another one. After a change to mix.exs the " <>
       "target needs a build of its own: update the project there, run `mix deps.get` in it and start it again"}
  end

  defp dependency(name, _there, nil, true) do
    {:note,
     "Only the target has the dependency #{name}, though mix.exs is the same here. It may be for its system, " <>
       "environment or variable only"}
  end

  defp dependency(name, _there, nil, false) do
    {:note,
     "Only the target has the dependency #{name}, and its mix.exs is another one. Update the project there " <>
       "when you can"}
  end

  defp dependency(name, _there, _here, _same_project?) do
    {:missing,
     "The dependency #{name} is another one there. Update the project on the target, run " <>
       "`mix deps.get` in it and start it again"}
  end

  defp texts(findings), do: Enum.map(findings, fn {_kind, text} -> text end)

  defp app(same, same), do: :same

  defp app(host, client) do
    {:problem,
     "The target runs #{host || "no app"}, and this project is #{client || "none"}. " <>
       "Start `mix hob.host` in the same project there"}
  end

  defp otp(same, same), do: :same

  defp otp(host, client) do
    {:problem,
     "OTP differs: the target runs #{host}, this machine #{client}. " <>
       "Install the same OTP release on both"}
  end

  defp elixir(same, same), do: :same

  defp elixir(host, client) do
    with {:ok, %{major: major, minor: minor}} <- Version.parse(host),
         {:ok, %{major: ^major, minor: ^minor}} <- Version.parse(client) do
      {:note,
       "Elixir differs a little: the target runs #{host}, this machine #{client}. " <>
         "That usually works, except between pre-releases"}
    else
      _different ->
        {:problem,
         "Elixir differs: the target runs #{host}, this machine #{client}. " <>
           "Install the same minor version on both"}
    end
  end

  defp native(nil, nil), do: []

  defp native(nil, client) do
    [
      {:problem,
       "The app needs a native library (#{client.version}, #{client.variant}) and the target " <>
         "has none. Build it on the target"}
    ]
  end

  defp native(host, nil) do
    [
      {:problem,
       "The target has a native library (#{host.version}, #{host.variant}) and this machine " <>
         "named none. Name the one the app was compiled against"}
    ]
  end

  defp native(host, client) do
    for key <- [:version, :variant, :sources], host[key] != client[key] do
      {:problem,
       "The native library's #{key} differs: the target has #{host[key]}, this machine " <>
         "#{client[key]}. Pushing can't change native code: build it again on the target"}
    end
  end
end
