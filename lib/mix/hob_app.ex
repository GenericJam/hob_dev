defmodule Mix.HobApp do
  @moduledoc """
  What `mix hob.host` and `mix hob.push` ask Mix and hob about the app. `HobDev.Host` and `HobDev.Push` know
  neither.
  """

  alias HobDev.Push.{Build, Version}

  # `hob_native` is the app's dependency and not this repository's.
  @request Hob.Native.NIF.Request
  @precompiled Hob.Native.Precompiled
  # The hob on Hex has no `Hob.Windows.reopen/0` yet.
  @compile {:no_warn_undefined, [@request, @precompiled, {Hob.Windows, :reopen, 0}]}

  @doc "Refuses to go on without a project, or in the root of an umbrella."
  @spec check_project!(String.t()) :: :ok
  def check_project!(task) do
    if Mix.Project.get() == nil or Mix.Project.umbrella?(),
      do: Mix.raise("Run #{task} in the folder of the app, where its mix.exs is.")

    :ok
  end

  @doc "The compiled project of the running task."
  @spec build!() :: Build.t()
  def build! do
    case Build.current(native()) do
      {:ok, build} -> build
      {:error, {path, reason}} -> Mix.raise("Can't read #{path}: #{inspect(reason)}")
    end
  end

  # The library is named by its sources, so it is known without loading it, which not every machine can.
  @spec native() :: Version.native() | nil
  defp native do
    root = Mix.Project.deps_paths()[:hob_native]

    cond do
      root == nil ->
        nil

      exported?(@request, :request, 0) and exported?(@precompiled, :sources_digest, 1) ->
        native(root, @request.request())

      true ->
        Mix.shell().error(
          "This hob_dev can't tell which native library this hob_native has, so it isn't compared with " <>
            "the other machine's. Is hob_dev as new as hob?"
        )

        nil
    end
  end

  defp exported?(module, name, arity),
    do: Code.ensure_loaded?(module) and function_exported?(module, name, arity)

  # Built without native code.
  defp native(_root, :none), do: nil

  defp native(root, {variant, _from_source?}) do
    Application.load(:hob_native)

    %{
      version: to_string(Application.spec(:hob_native, :vsn)),
      variant: variant,
      sources: @precompiled.sources_digest(root)
    }
  end

  @doc """
  Takes the protocols that Mix consolidated out of this VM, and puts the ordinary ones in their place.

  A consolidated protocol has a fixed list of its implementations. One that a push brings isn't in it, and
  isn't used: without an error, if the protocol falls back to `Any`. `--no-protocol-consolidation`
  isn't enough, because Mix uses what an earlier compilation left. The files stay as they are, for the
  next `mix run`.
  """
  @spec use_open_protocols() :: :ok
  def use_open_protocols do
    dir = Mix.Project.consolidation_path()

    case File.ls(dir) do
      {:ok, files} ->
        Code.delete_path(dir)

        for file <- files, Path.extname(file) == ".beam" do
          protocol = file |> Path.rootname() |> String.to_atom()
          :code.purge(protocol)
          :code.delete(protocol)
        end

        :ok

      # The project has consolidation turned off.
      {:error, :enoent} ->
        :ok
    end
  end

  @doc """
  Has hob keep this VM running when the app's last window is closed, or its Quit is used. `mix hob.host`
  runs in the same VM, and somebody would have to go to that machine to start it again.

  To be called before the app starts. A hob that doesn't know the setting ignores it.
  """
  @spec stay_running() :: :ok
  def stay_running, do: Application.put_env(:hob, :stay_running, true, persistent: true)

  @doc "Whether this hob can open an app's first windows again."
  @spec can_reopen?() :: boolean()
  def can_reopen?, do: exported?(Hob.Windows, :reopen, 0)

  @doc "Opens the app's first windows that aren't open, or returns why that can't be, as text."
  @spec reopen() :: :ok | {:error, String.t()}
  def reopen do
    if can_reopen?(),
      do: Hob.Windows.reopen(),
      else: {:error, "This hob can't open the app's windows again. End this and start it again."}
  rescue
    # There is none, as in an app of `Hob.View` or while it starts again, or there are several.
    error in [ArgumentError] ->
      {:error, "The app's windows can't be opened again: #{Exception.message(error)}."}
  end

  @doc """
  Has every window drawn again, with the modules that are there now. Returns what went wrong, as text: a
  window whose new code fails keeps what it showed.
  """
  @spec draw_again() :: [String.t()]
  def draw_again do
    for runtime <- Hob.Inspector.runtimes(), text = draw_again(runtime), do: text
  end

  defp draw_again(runtime) do
    case Hob.Runtime.refresh(runtime) do
      {:ok, _snapshot} ->
        nil

      {:error, {:render_failed, error, stack}} when is_exception(error) ->
        Exception.format(:error, error, stack)

      {:error, reason} ->
        inspect(reason)
    end
  catch
    # It ended, or is busy for longer than the call waits. Neither may end the host.
    :exit, reason -> Exception.format_exit(reason)
  end
end
