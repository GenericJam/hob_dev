defmodule HobDev.Push.Version do
  @moduledoc """
  What has to be the same on both machines before a module is sent.

  - The OTP release: code compiled for one may not load, or may misbehave, on another.
  - Elixir's major and minor version: compiled code calls functions inside Elixir that move
    between minor versions. A difference within a minor version is only pointed out.
  - The native library, when either side names one. Pushing modules can't change Rust code.

  The operating system and processor are expected to differ and aren't compared.
  """

  @enforce_keys [:otp, :elixir]
  defstruct [:otp, :elixir, :native]

  @typedoc """
  `variant` is how the library was built, for example with or without the inspector, and
  `sources` a digest of the source it was built from.
  """
  @type native :: %{version: String.t(), variant: String.t(), sources: String.t()}

  @type t :: %__MODULE__{otp: String.t(), elixir: String.t(), native: native() | nil}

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
  @spec check(t(), t()) :: {:ok, notes :: [String.t()]} | {:error, problems :: [String.t(), ...]}
  def check(%__MODULE__{} = host, %__MODULE__{} = client) do
    {problems, notes} =
      [otp(host.otp, client.otp), elixir(host.elixir, client.elixir)]
      |> Enum.concat(native(host.native, client.native))
      |> Enum.reject(&(&1 == :same))
      |> Enum.split_with(&match?({:problem, _text}, &1))

    if problems == [], do: {:ok, texts(notes)}, else: {:error, texts(problems)}
  end

  defp texts(findings), do: Enum.map(findings, fn {_kind, text} -> text end)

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
