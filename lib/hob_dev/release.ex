defmodule HobDev.Release do
  @moduledoc """
  Makes the packages for the system this runs on: a new release, that system's packager, and the
  finished files with their checksums. `mix hob.release` is the way to it; `docs/release.md` is
  its page.
  """

  require Logger

  alias HobDev.Release.{App, Linux, MacOS, Windows}

  @type system :: :linux | :macos | :windows

  @typedoc """
  `notes` are facts about the packages, `warnings` what the author should act on, and `unchecked`
  what nobody has looked at.
  """
  @type result :: %{
          files: [%{path: Path.t(), size: non_neg_integer(), sha256: String.t()}],
          notes: [String.t()],
          warnings: [String.t()],
          unchecked: [String.t()]
        }

  @info_options [:build_version, :document_types, :minimum_system_version, :usage_descriptions]

  @mac_warning "People who download it are told that Apple can't check it for malicious " <>
                 "software, and can open it only with Open Anyway, in System Settings under " <>
                 "Privacy & Security."

  @doc "The system to package for, which is the one this runs on."
  @spec system({atom(), atom()}) :: {:ok, system()} | {:error, String.t()}
  def system(os_type \\ :os.type()) do
    case os_type do
      {:unix, :linux} ->
        {:ok, :linux}

      {:unix, :darwin} ->
        {:ok, :macos}

      {:win32, _name} ->
        {:ok, :windows}

      {_family, name} ->
        {:error, "hob has packages for Linux, macOS and Windows, not for #{name}."}
    end
  end

  @spec name(system()) :: String.t()
  def name(:linux), do: "Linux"
  def name(:macos), do: "macOS"
  def name(:windows), do: "Windows"

  @doc """
  What this machine lacks for `system`'s packages, as sentences that say how to get it. `options`
  are those under the system's name in `hob.exs`, here and below.
  """
  @spec machine_problems(system(), keyword()) :: [String.t()]
  def machine_problems(:linux, _options), do: Linux.tool_problems()

  def machine_problems(:macos, options) do
    profile = options[:notary_profile]

    unsigned =
      if profile && signing_identity(options) == "-",
        do: [
          "hob.exs, macos: notary_profile needs a signing_identity, as Apple notarizes only " <>
            "what is signed with a Developer ID."
        ],
        else: []

    login = if profile, do: {:keychain_profile, profile}
    unsigned ++ MacOS.tool_problems(signing_identity(options), login)
  end

  def machine_problems(:windows, options), do: Windows.tool_problems(windows_options(options))

  @doc "What to know about `system`'s packages before they are made, such as that they aren't signed."
  @spec warnings(system(), App.t(), keyword()) :: [String.t()]
  def warnings(:linux, app, options), do: Linux.early_warnings(app, options)

  def warnings(:macos, _app, options) do
    cond do
      signing_identity(options) == "-" ->
        [
          "The app isn't signed with a Developer ID. #{@mac_warning} " <>
            "To change that, set signing_identity and notary_profile under macos in hob.exs."
        ]

      options[:notary_profile] == nil ->
        [
          "The app is signed, but not notarized by Apple. #{@mac_warning} " <>
            "To change that, set notary_profile under macos in hob.exs."
        ]

      true ->
        []
    end
  end

  def warnings(:windows, _app, options) do
    if options[:sign],
      do: [
        "Windows may still warn people of the signed installer until enough of them have " <>
          "downloaded it."
      ],
      else: [
        "The installer and the app aren't signed. People who download them see \"Windows " <>
          "protected your PC\" and have to choose Run anyway, which some companies don't allow. " <>
          "Smart App Control on Windows 11 can block them altogether. To change that, set sign " <>
          "under windows in hob.exs."
      ]
  end

  @doc """
  Makes `app`'s packages and puts them in `output_dir`: all of them, or none and the reason.

  `build` gets a path that doesn't exist and makes the release there; `app.release_dir` isn't used.
  Everything is made in a folder of its own inside `output_dir`, so nothing of an earlier run gets
  in, and what a run that fails has made is gone.
  """
  @spec run(
          system(),
          App.t(),
          Path.t(),
          keyword(),
          (Path.t() -> :ok | {:error, String.t()})
        ) :: {:ok, result()} | {:error, String.t()}
  def run(system, %App{} = app, output_dir, options, build) do
    output_dir = Path.expand(output_dir)
    # Beside the results, so that putting them in place is a rename.
    unique = "#{System.pid()}-#{System.unique_integer([:positive])}"
    work = Path.join(output_dir, ".build-#{unique}")
    app = %{app | release_dir: Path.join(work, "release")}

    try do
      File.mkdir_p!(work)

      with :ok <- build.(app.release_dir),
           :ok <- check_contents(app.release_dir),
           {:ok, made} <- package(system, app, Path.join(work, "packages"), options),
           {:ok, files} <- put_in_place(made.files, output_dir, Path.join(work, "replaced")) do
        {:ok,
         %{made | files: Enum.map(files, &describe/1)} |> Map.put(:unchecked, unchecked(system))}
      end
    after
      with {:error, reason, path} <- File.rm_rf(work),
           do: Logger.warning("#{work} is left over: can't delete #{path}: #{inspect(reason)}")
    end
  rescue
    # A full disk, or a folder that may not be written to.
    error in [File.Error, File.CopyError, File.RenameError, File.LinkError] ->
      {:error, Exception.message(error)}
  end

  defp check_contents(release_dir) do
    case File.ls(Path.join(release_dir, "lib")) do
      {:ok, names} ->
        if Enum.any?(names, &String.starts_with?(&1, "hob_dev-")),
          do:
            {:error,
             "The release has hob_dev in it, which is for development only. This shows what " <>
               "brings it: mix deps.tree --only prod"},
          else: :ok

      {:error, reason} ->
        {:error,
         "mix release made no release: can't read #{release_dir}/lib: #{:file.format_error(reason)}."}
    end
  end

  defp package(:linux, app, dir, options) do
    with {:ok, result} <- Linux.package(app, dir, options) do
      note =
        "The app needs glibc #{result.glibc} or later. For older systems, build on an older one."

      {:ok, %{files: [result.deb, result.tarball], notes: [note], warnings: result.warnings}}
    end
  end

  defp package(:macos, app, dir, options) do
    identity = signing_identity(options)

    {packaged, lacking} =
      with_warnings(&MacOS.package(app, dir, [warn: &1] ++ Keyword.take(options, @info_options)))

    with {:ok, bundle} <- packaged,
         {:ok, _signed} <- MacOS.sign(app, bundle, identity, options[:entitlements] || %{}),
         image = Path.rootname(bundle, ".app") <> ".dmg",
         {:ok, dmg} <- MacOS.create_dmg(app, bundle, image, identity),
         {:ok, notes} <- notarize(dmg, options[:notary_profile]) do
      {:ok, %{files: [dmg], notes: notes, warnings: warnings(:macos, app, options) ++ lacking}}
    end
  end

  defp package(:windows, app, dir, options) do
    {packaged, lacking} =
      with_warnings(&Windows.package(app, dir, [warn: &1] ++ windows_options(options)))

    with {:ok, made} <- packaged do
      {:ok,
       %{
         files: [made.installer, made.zip],
         notes: [],
         warnings: warnings(:windows, app, options) ++ lacking
       }}
    end
  end

  # These two hand over what the licence notices lack one sentence at a time.
  defp with_warnings(package) do
    ref = make_ref()
    result = package.(&send(self(), {ref, &1}))
    {result, received(ref)}
  end

  defp received(ref) do
    receive do
      {^ref, warning} -> [warning | received(ref)]
    after
      0 -> []
    end
  end

  # `"-"` is what `codesign` calls no certificate, and somebody may write that.
  defp signing_identity(options), do: options[:signing_identity] || "-"

  defp notarize(_dmg, nil), do: {:ok, []}

  defp notarize(dmg, profile) do
    with {:ok, id} <- MacOS.notarize(dmg, {:keychain_profile, profile}),
         :ok <- MacOS.staple(dmg),
         do: {:ok, ["Apple has notarized the disk image, as submission #{id}."]}
  end

  defp windows_options(options) do
    {rcedit, options} = Keyword.pop(options, :rcedit)
    if rcedit, do: [tools: %{rcedit: rcedit}] ++ options, else: options
  end

  # Whatever has the same names is kept in `aside` until all the new files are in place.
  defp put_in_place(files, output_dir, aside) do
    File.mkdir_p!(aside)
    targets = Enum.map(files, &Path.join(output_dir, Path.basename(&1)))

    # A link as such, wherever it leads. A folder stays, and stops the rename that follows.
    earlier =
      for target <- targets,
          {:ok, %{type: type}} when type != :directory <- [File.lstat(target)],
          do: {target, Path.join(aside, Path.basename(target))}

    with :ok <- move(earlier ++ Enum.zip(files, targets), []), do: {:ok, targets}
  end

  defp move([], _done), do: :ok

  defp move([{from, to} | rest], done) do
    case File.rename(from, to) do
      :ok ->
        move(rest, [{from, to} | done])

      {:error, reason} ->
        for {from, to} <- done, do: File.rename!(to, from)
        {:error, "Can't write #{to}: #{:file.format_error(reason)}."}
    end
  end

  # Read back from where the author will find it.
  defp describe(path) do
    hash =
      path
      |> File.stream!(1_048_576)
      |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
      |> :crypto.hash_final()

    %{path: path, size: File.stat!(path).size, sha256: Base.encode16(hash, case: :lower)}
  end

  defp unchecked(:linux) do
    [
      "Whether the app opens its window: it was started only as far as Erlang.",
      "Installing: neither the .deb nor the tarball was installed."
    ]
  end

  defp unchecked(:macos) do
    [
      "Whether the app starts and opens its window.",
      "Whether it needs a library that other Macs don't have, such as Homebrew's OpenSSL. " <>
        "The macOS page has a command that finds them."
    ]
  end

  defp unchecked(:windows) do
    [
      "Whether the app starts and opens its window.",
      "Installing: the installer was made, not run."
    ]
  end
end
