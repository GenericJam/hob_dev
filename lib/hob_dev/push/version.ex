defmodule HobDev.Push.Version do
  @moduledoc """
  What has to be the same on both machines before a module is sent, and what else has to be, for a push
  to be all of the change.

  - The OTP release: code compiled for one may not load, or may misbehave, on another.
  - Elixir's major and minor version: compiled code calls functions inside Elixir that move
    between minor versions. A difference within a minor version is only pointed out.
  - The native library, when either side names one. Pushing modules can't change Rust code.
  - The app: the target may be running another one.

  A dependency that isn't given as a path isn't pushed, so one that is another one there, or missing, is
  told as `missing`. The modules are sent all the same. One that the target's own project names and leaves out,
  for its system, isn't told; nor is any if `mix.exs` is the same on both machines. One that only the target
  has is a note, because the modules from here don't need it.

  The operating system and processor are expected to differ and aren't compared.
  """

  @enforce_keys [:otp, :elixir]
  defstruct [
    :otp,
    :elixir,
    native: nil,
    app: nil,
    project: <<0::256>>,
    deps: %{},
    left_out: %{}
  ]

  @typedoc """
  `variant` is how the library was built, for example with or without the inspector, and
  `sources` a digest of the source it was built from.
  """
  @type native :: %{version: String.t(), variant: String.t(), sources: String.t()}

  @typedoc "`app`, `project`, `deps` and `left_out` are those of `HobDev.Push.Build`."
  @type t :: %__MODULE__{
          otp: String.t(),
          elixir: String.t(),
          native: native() | nil,
          app: String.t() | nil,
          project: <<_::256>>,
          deps: %{String.t() => <<_::256>>},
          left_out: %{String.t() => <<_::256>>}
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

    if problems == [],
      do: {:ok, texts(notes) ++ only_there(host, client), missing(host, client)},
      else: {:error, texts(problems)}
  end

  defp missing(host, client) do
    for {name, hash} <- Enum.sort(client.deps),
        text = dependency(name, hash, host, client),
        do: text
  end

  defp only_there(%{project: same}, %{project: same}), do: []

  defp only_there(host, client) do
    for {name, _hash} <- Enum.sort(host.deps),
        not is_map_key(client.deps, name) and not is_map_key(client.left_out, name),
        do:
          "Only the target has the dependency #{name}. Its project is older or newer than this one: " <>
            "update it when you can"
  end

  defp dependency(name, hash, %{deps: deps} = host, client) do
    case deps do
      %{^name => ^hash} ->
        nil

      %{^name => _other} ->
        "The dependency #{name} is another one there. Update the project on the target, run " <>
          "`mix deps.get` in it and start it again"

      %{} when host.project == client.project ->
        nil

      %{} when :erlang.map_get(name, host.left_out) == hash ->
        nil

      %{} ->
        "The target has no dependency #{name}. Update the project on the target, run " <>
          "`mix deps.get` in it and start it again"
    end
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
