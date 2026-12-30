defmodule HobDev.Release.NoticesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import HobDev.Release.TestSupport
  import HobDev.TestSupport.Files, only: [temp_dir: 0]

  alias HobDev.Release.Notices
  alias HobDev.Release.Notices.{Package, Runtime, Text}

  @moduletag :tmp_dir

  @erts to_string(:erlang.system_info(:version))
  @hob_notices "lib/hob_native-0.1.0/priv/THIRD_PARTY_NOTICES.md"

  setup_all do
    project = temp_dir()

    write_tree!(project, %{
      "mix.exs" => """
      defmodule HobDev.NoticesTest.Sample do
        use Mix.Project
        def project, do: [app: :sample, version: "1.0.0", deps: deps()]
        defp deps do
          git = [git: "https://localhost/nowhere", subdir: "apps/part"]

          [{:ours, path: "ours"}, {:theirs, path: "theirs"}, {:mixed, path: "mixed"}] ++
            [{:part, git}, {:sparse, Keyword.put(git, :subdir, "apps/sparse")}] ++
            [{:above, Keyword.put(git, :subdir, "apps/above")}]
        end
      end
      """,
      "ours/lib/ours.ex" => "",
      "theirs/LICENSE" => "The licence of theirs",
      "theirs/examples/demo/mix.exs" => "",
      "theirs/examples/demo/deps/other/LICENSE" => "The licence of an example's dependency",
      "theirs/dist/THIRD-PARTY-NOTICES.txt" => "The notices made last time",
      "mixed/c_src/zoo/LICENSES/MIT.txt" => "The licence of a zoo in our own code",
      "mixed/priv/fonts/OFL.txt" => "The licence of a font in our own code",
      "mixed/LICENSE.pdf" => <<0>>,
      "deps/part/LICENSE" => "The licence of a repository",
      "deps/part/apps/part/README.md" => "",
      "deps/sparse/apps/sparse/README.md" => "",
      "deps/sidecar/README.md.license" => "SPDX-License-Identifier: CC0-1.0",
      "secret.txt" => "A secret of this computer",
      "deps/linked/LICENSE" => {:link, "../../secret.txt"},
      "deps/linked/COPYING" => {:link, "nowhere"},
      "deps/linked/LICENSES" => {:link, "../../theirs"},
      "deps/inside/LICENSE" => {:link, "docs/mit.txt"},
      "deps/inside/docs/mit.txt" => "The licence behind a link",
      "deps/above/LICENSE" => {:link, "../../secret.txt"},
      "deps/above/apps/above/README.md" => "",
      "deps/large/LICENSE" => String.duplicate("a", Package.largest() + 1),
      "deps/largest/LICENSE" => String.duplicate("a", Package.largest()),
      "deps/read_me/LICENSES_README" => "The licences are in LICENSES",
      "deps/read_me/LICENSES/README.md" => "Read these licences",
      "deps/both/LICENSE" => "\uFEFF\r\n  The licence of both\r\nin two lines\r\n",
      "deps/both/NOTICE" => "The notice of both",
      "deps/both/hex_metadata.config" => metadata("2.0.0", ["MIT", "Apache-2.0"]),
      "deps/bare/README.md" => "No licence here",
      "deps/bare/hex_metadata.config" => metadata("0.1.0", ["Apache-2.0"]),
      "deps/noticed/NOTICE" => "Only a notice",
      "deps/noticed/c_src/zoo/COPYING" => "The licence of the zoo",
      "deps/noticed/_build/dev/LICENSE" => "The licence of a build",
      "deps/noticed/assets/node_modules/a/LICENSE" => "The licence of a node module",
      "deps/old/LICENSE" => "An old licence",
      "deps/old/hex_metadata.config" => metadata("1.0.0", ["MIT"]),
      "deps/spaced/LICENSE" => "An  old\nlicence",
      "deps/scanned/LICENSE.pdf" => "%PDF" <> <<0, 1, 2>>,
      "deps/hob_native/LICENSE" => "The licence of hob",
      "deps/hob_native/native/compat/gpui/LICENSE-APACHE" => "The licence of gpui"
    })

    {:ok, project: project, mix: start_mix(project)}
  end

  # Another VM, in which Mix runs the sample project. In this one it runs hob_dev, and takes any
  # further project for a dependency of that.
  defp start_mix(project) do
    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
    {:ok, mix, _node} = :peer.start_link(%{connection: :standard_io, args: paths})
    :ok = :peer.call(mix, File, :cd, [project])
    {:ok, _apps} = :peer.call(mix, Application, :ensure_all_started, [:mix])
    :peer.call(mix, Code, :require_file, ["mix.exs"])
    mix
  end

  defp metadata(version, licences) do
    list = Enum.map_join(licences, ",", &~s(<<"#{&1}">>))
    ~s({<<"version">>,<<"#{version}">>}.\n{<<"licenses">>,[#{list}]}.\n)
  end

  # As much of a release as the notices are made from: `names` are the folders in lib/.
  defp release(dir, names, files \\ %{}) do
    listed = for name <- names, into: %{}, do: {"lib/#{name}/ebin/x.app", ""}

    write_tree!(
      dir,
      %{
        "releases/start_erl.data" => "#{@erts} 1.0.0",
        "releases/1.0.0/sample.rel" => "",
        "erts-#{@erts}/bin/beam.smp" => "beam"
      }
      |> Map.merge(listed)
      |> Map.merge(files)
    )
  end

  defp collect(mix, release) do
    assert {:ok, %{text: text, warnings: warnings}} =
             :peer.call(mix, Notices, :collect, [release], 30_000)

    {text, warnings}
  end

  defp list(text), do: text |> String.split("\nTEXTS\n") |> hd()

  # `name version` of everything in the list, in its order.
  defp named(text) do
    for [_line, name] <- Regex.scan(~r/^- (\S+ [^\s:]+): /m, list(text)), do: name
  end

  defp count(text, part), do: length(String.split(text, part)) - 1

  describe "collect/1" do
    test "names each application in lib/ but the app itself", %{mix: mix, tmp_dir: tmp} do
      names = ~w(sample-1.0.0 both-2.0.0 kernel-11.0.4 elixir-1.20.1 theirs-0.9.0 bare-0.1.0-rc.1)
      {text, _warnings} = collect(mix, release(tmp, names))

      assert named(text) ==
               ["erts #{@erts}", "kernel 11.0.4", "elixir 1.20.1"] ++
                 ["bare 0.1.0-rc.1", "both 2.0.0", "theirs 0.9.0"]

      assert text =~ "The app's own code isn't covered: sample 1.0.0\n"
    end

    test "has a package's licence and notice, as plain text", %{mix: mix, tmp_dir: tmp} do
      {text, warnings} = collect(mix, release(tmp, ~w(sample-1.0.0 both-2.0.0)))
      assert warnings == []
      assert text =~ ~r/^- both 2.0.0: MIT, Apache-2.0 \[\d+\] \[\d+\]$/m

      assert text =~
               ~r/^\[\d+\] both 2.0.0: LICENSE\n=+\n\n  The licence of both\nin two lines\n/m

      assert text =~ ~r/^\[\d+\] both 2.0.0: NOTICE\n=+\n\nThe notice of both\n/m
    end

    test "warns of a package without a licence file and names what it declares", context do
      release = release(context.tmp_dir, ~w(sample-1.0.0 bare-0.1.0 noticed-3.0.0))
      {text, warnings} = collect(context.mix, release)

      assert warnings == [
               "bare 0.1.0 comes without a licence file. Its metadata says Apache-2.0.",
               "noticed 3.0.0 comes without a licence file, and without metadata that names a licence."
             ]

      assert text =~ "- bare 0.1.0: Apache-2.0; no licence file found\n"
      assert text =~ "- noticed 3.0.0: no licence found ["
    end

    test "has the licences of sources inside a package, but not of what was built or fetched",
         %{mix: mix, tmp_dir: tmp} do
      {text, _warnings} = collect(mix, release(tmp, ~w(sample-1.0.0 noticed-3.0.0)))
      assert text =~ "noticed 3.0.0: c_src/zoo/COPYING\n"
      assert text =~ "The licence of the zoo"
      refute text =~ "The licence of a build"
      refute text =~ "The licence of a node module"
    end

    test "finds a licence that is only in the release", %{mix: mix, tmp_dir: tmp} do
      files = %{"lib/gone-1.0.0/priv/fonts/OFL-LICENSE.txt" => "The licence of a font"}
      {text, warnings} = collect(mix, release(tmp, ~w(sample-1.0.0 gone-1.0.0), files))
      assert text =~ "gone 1.0.0: priv/fonts/OFL-LICENSE.txt\n"

      assert warnings == [
               "gone 1.0.0: its source wasn't found, so its licence isn't in the notices."
             ]
    end

    test "takes a path dependency for the app's own only if it has no licence", context do
      release = release(context.tmp_dir, ~w(sample-1.0.0 ours-0.2.0 theirs-0.9.0))
      {text, [warning]} = collect(context.mix, release)

      assert warning =~ "path dependencies without a licence file: ours 0.2.0."
      assert text =~ "The app's own code isn't covered: ours 0.2.0, sample 1.0.0\n"
      assert text =~ ~r/^- theirs 0.9.0: see \[\d+\]$/m
      assert text =~ "The licence of theirs"
    end

    test "keeps others' licences that are inside the app's own path dependency", context do
      {text, warnings} =
        collect(context.mix, release(context.tmp_dir, ~w(sample-1.0.0 mixed-0.1.0)))

      assert text =~ ~r/^- mixed 0.1.0: the app's own, with others' work inside \[\d+\] \[\d+\]$/m
      assert text =~ "The licence of a zoo in our own code"
      assert text =~ "The licence of a font in our own code"

      assert ["mixed 0.1.0: LICENSE.pdf isn't plain text and was left out.", own] = warnings
      assert own =~ "Taken for your own code"
    end

    test "leaves out other projects inside a package, and notices made before", context do
      {text, []} = collect(context.mix, release(context.tmp_dir, ~w(sample-1.0.0 theirs-0.9.0)))
      assert text =~ "The licence of theirs"
      refute text =~ "The licence of an example's dependency"
      refute text =~ "The notices made last time"
    end

    test "takes a dependency for a package, also when the release has its name", context do
      release = release(context.tmp_dir, ~w(sample-1.0.0 theirs-0.9.0))
      folder = Path.join(release, "releases/1.0.0")
      File.rename!(Path.join(folder, "sample.rel"), Path.join(folder, "theirs.rel"))
      {text, []} = collect(context.mix, release)
      assert text =~ "The licence of theirs"
      assert text =~ "The app's own code isn't covered: sample 1.0.0\n"
    end

    test "finds the licence of a repository that a dependency is one folder of", context do
      release = release(context.tmp_dir, ~w(sample-1.0.0 part-1.0.0 sparse-1.0.0))
      {text, [warning]} = collect(context.mix, release)
      assert text =~ "The licence of a repository"

      assert warning ==
               "sparse 1.0.0 comes without a licence file. It is a folder of a git repository, " <>
                 "and what was fetched of that has none above it either."
    end

    test "never reads a link that leads out of its package, and says so", context do
      release = release(context.tmp_dir, ~w(sample-1.0.0 linked-1.0.0 above-1.0.0))
      {text, warnings} = collect(context.mix, release)
      refute text =~ "A secret of this computer"
      refute text =~ "The licence of theirs"

      for file <-
            ["above 1.0.0: LICENSE"] ++
              Enum.map(~w(COPYING LICENSE LICENSES), &"linked 1.0.0: #{&1}"),
          do:
            assert(
              ("#{file} is a link, and not a relative one to a file in the package, " <>
                 "so it was left out.") in warnings
            )

      assert Enum.any?(warnings, &(&1 =~ "linked 1.0.0 comes without a licence file"))
    end

    test "reads a link to a file in the package", %{mix: mix, tmp_dir: tmp} do
      {text, warnings} = collect(mix, release(tmp, ~w(sample-1.0.0 inside-1.0.0)))
      assert warnings == []
      assert text =~ "inside 1.0.0: LICENSE\n"
      assert text =~ "The licence behind a link"
    end

    test "leaves out a file that is too large, and says so", %{mix: mix, tmp_dir: tmp} do
      {text, warnings} = collect(mix, release(tmp, ~w(sample-1.0.0 large-1.0.0 largest-1.0.0)))

      assert warnings == [
               "large 1.0.0 comes without a licence file, and without metadata that names a licence.",
               "large 1.0.0: LICENSE is larger than 5 MB and was left out."
             ]

      assert text =~ "largest 1.0.0: LICENSE\n"
    end

    test "doesn't take a README about licences for one", %{mix: mix, tmp_dir: tmp} do
      {text, [warning]} = collect(mix, release(tmp, ~w(sample-1.0.0 read_me-1.0.0)))
      assert warning =~ "read_me 1.0.0 comes without a licence file"
      assert text =~ "Read these licences"
    end

    test "names the release that has a start script, of several .rel files", context do
      files = %{"releases/1.0.0/aaa.rel" => "", "releases/1.0.0/start.rel" => ""}
      release = release(context.tmp_dir, ["sample-1.0.0"], files)

      assert {:error, message} = :peer.call(context.mix, Notices, :collect, [release])
      assert message =~ "has aaa.rel, sample.rel, start.rel. Delete the folder"

      for script <- ["bin/sample", "bin/sample.bat"] do
        write_tree!(release, %{script => ""})

        assert {"THIRD-PARTY NOTICES\n\nsample 1.0.0 contains" <> _rest, []} =
                 collect(context.mix, release)

        File.rm!(Path.join(release, script))
      end
    end

    test "doesn't take the licence of one file for the package's", context do
      {text, [warning]} =
        collect(context.mix, release(context.tmp_dir, ~w(sample-1.0.0 sidecar-1.0.0)))

      assert warning =~ "sidecar 1.0.0 comes without a licence file"
      assert text =~ "SPDX-License-Identifier: CC0-1.0"
    end

    test "says when the licence is another version's, or isn't text", context do
      release = release(context.tmp_dir, ~w(sample-1.0.0 old-1.1.0 scanned-1.0.0))
      {_text, warnings} = collect(context.mix, release)

      assert "old 1.1.0: the licence is from version 1.0.0, which is in deps." in warnings
      assert "scanned 1.0.0: LICENSE.pdf isn't plain text and was left out." in warnings
      assert Enum.any?(warnings, &(&1 =~ "scanned 1.0.0 comes without a licence file"))
    end

    test "gives a text once that differs only in spaces", %{mix: mix, tmp_dir: tmp} do
      release = release(tmp, ~w(sample-1.0.0 old-1.0.0 spaced-1.0.0))
      {text, _warnings} = collect(mix, release)
      assert text =~ ~r/^\[\d+\] old 1.0.0: LICENSE, spaced 1.0.0: LICENSE$/m
      refute text =~ "An  old\nlicence"
    end

    test "joins hob's own notices on once, without what they already cover", context do
      names = ~w(sample-1.0.0 hob_native-0.1.0)
      with_notices = Path.join(context.tmp_dir, "with")
      release(with_notices, names, %{@hob_notices => "# Third-party notices\n\nCrates"})
      {text, warnings} = collect(context.mix, with_notices)

      assert warnings == []
      assert count(text, "# Third-party notices\n\nCrates\n") == 1
      assert text =~ "The licence of hob"
      refute text =~ "The licence of gpui"

      without = release(Path.join(context.tmp_dir, "without"), names)
      assert {_text, [warning]} = collect(context.mix, without)
      assert warning =~ "hob_native 0.1.0 has no readable priv/THIRD_PARTY_NOTICES.md"
    end

    test "is the same wherever the release is, and names no folder of this computer", context do
      names = ~w(sample-1.0.0 both-2.0.0 bare-0.1.0 ours-0.2.0 stdlib-8.1.1 crypto-5.10)

      [{one, _}, {other, _}] =
        for {folder, names} <- [{"one", names}, {"two/other", Enum.reverse(names)}],
            do: collect(context.mix, release(Path.join(context.tmp_dir, folder), names))

      assert one == other

      for folder <- [context.tmp_dir, context.project, System.user_home!(), File.cwd!()],
          do: refute(one =~ folder)
    end

    test "names what in lib/ isn't an application", %{mix: mix, tmp_dir: tmp} do
      release = release(tmp, ["sample-1.0.0"], %{"lib/extra/file" => ""})
      {_text, warnings} = collect(mix, release)
      assert warnings == ["lib/extra in the release isn't named in the notices."]
    end

    test "takes only folders for applications, and their names from the .app file", context do
      files = %{
        "lib/stray-1.0.0" => "a file",
        "lib/my-odd-app-1.0-rc.1/ebin/my-odd-app.app" => "",
        "lib/no-app-file-1.0.0/README.md" => ""
      }

      {text, warnings} = collect(context.mix, release(context.tmp_dir, ["sample-1.0.0"], files))
      assert named(text) == ["erts #{@erts}", "my-odd-app 1.0-rc.1"]

      for name <- ["no-app-file-1.0.0", "stray-1.0.0"],
          do: assert("lib/#{name} in the release isn't named in the notices." in warnings)
    end

    test "is an error without a release", %{tmp_dir: tmp} do
      assert Notices.collect(tmp) ==
               {:error, "There is no release in #{tmp}. Run mix release first."}
    end

    test "says so when no Mix project runs, and still names every package", %{tmp_dir: tmp} do
      release = release(tmp, ~w(sample-1.0.0 both-2.0.0))

      script = """
      {:ok, notices} = HobDev.Release.Notices.collect(#{inspect(release)})
      IO.puts([Enum.intersperse(notices.warnings, "\\n"), "\\n", notices.text])
      """

      ebin = Path.join(Application.app_dir(:hob_dev), "ebin")
      {output, 0} = System.cmd("elixir", ["-pa", ebin, "-e", script])
      assert output =~ ~r/\ANo Mix project is running/
      assert output =~ "both 2.0.0: its source wasn't found"
      assert output =~ "- both 2.0.0: no licence found\n"
    end

    test "finds the dependencies that Mix fetched", %{tmp_dir: tmp} do
      version = to_string(Application.spec(:plug, :vsn))
      assert {:ok, notices} = Notices.collect(release(tmp, ["sample-1.0.0", "plug-" <> version]))
      assert notices.warnings == []
      licence = String.trim(File.read!(Path.join(Mix.Project.deps_paths().plug, "LICENSE")))
      assert notices.text =~ licence
    end
  end

  describe "what is compiled into Erlang" do
    @static ~s(\0OPENSSLDIR: "/ssl"\0)

    defp crypto(context, library, extension \\ "so") do
      files = %{"lib/crypto-5.10/priv/lib/crypto.#{extension}" => <<0xFF, library::binary>>}
      folder = Path.join(context.tmp_dir, "#{System.unique_integer([:positive])}")
      collect(context.mix, release(folder, ~w(sample-1.0.0 crypto-5.10), files))
    end

    test "names OpenSSL only when crypto has it inside", context do
      # Erlang's own code has the version, whichever way it was linked.
      {text, []} = crypto(context, "\0OpenSSL 3.0.13 30 Jan 2024\0")
      refute text =~ "OpenSSL"

      {text, []} = crypto(context, "\0OpenSSL 3.5.5 27 Jan 2026\0" <> @static, "dll")
      assert text =~ ~r/^    contains OpenSSL 3.5.5: Apache-2.0 \[\d+\]$/m

      {text, []} = crypto(context, "\0OpenSSL 1.1.1w  11 Sep 2023\0" <> @static)
      assert text =~ "contains OpenSSL 1.1.1w: OpenSSL and SSLeay licences"
      assert text =~ "Copyright (C) 1995-1998 Eric Young"

      {text, []} = crypto(context, "\0OpenSSL 10.0.0 1 Jan 2035\0" <> @static)
      assert text =~ "contains OpenSSL 10.0.0: Apache-2.0"
    end

    test "finds a string wherever it is in a large file, without reading that whole", context do
      release = release(context.tmp_dir, ["crypto-5.10"])
      library = Path.join(release, "lib/crypto-5.10/priv/lib/crypto.so")
      File.mkdir_p!(Path.dirname(library))
      piece = 1_048_576

      for place <- [0, piece - 30, piece - 12, piece - 1, piece, 200 * piece] do
        # With nothing written in between, so that it takes no room on the disk.
        File.open!(library, [:write, :raw], fn file ->
          :ok = :file.pwrite(file, place, "OpenSSL 3.5.5 27 Jan 2026" <> @static)
          :ok = :file.pwrite(file, 256 * piece, "end")
        end)

        {items, []} = within(64, fn -> Runtime.erlang(release, [{"crypto", "5.10"}]) end)
        assert %{parts: [%{name: "OpenSSL 3.5.5"}]} = List.last(items)
      end
    end

    # What `fun` returns, from a process that is killed when it uses more than `megabytes`.
    defp within(megabytes, fun) do
      size = div(megabytes * 1_048_576, :erlang.system_info(:wordsize))
      limit = %{size: size, kill: true, error_logger: false, include_shared_binaries: true}

      {pid, monitor} =
        :erlang.spawn_opt(fn -> exit({:done, fun.()}) end, [:monitor, max_heap_size: limit])

      assert_receive {:DOWN, ^monitor, :process, ^pid, reason}, 30_000
      assert {:done, result} = reason
      result
    end

    test "warns of a cryptography library it doesn't know", context do
      {_text, [warning]} = crypto(context, "\0LibreSSL 4.0.0\0" <> @static)
      assert warning =~ "crypto 5.10 has a cryptography library inside that hob_dev doesn't know"
    end

    test "names zlib only when the emulator has it inside", context do
      for {code, inside?} <- [
            {" inflate 1.3.2 Copyright 1995-2026 Mark Adler ", true},
            {"libz.so.1", false}
          ] do
        files = %{"erts-#{@erts}/bin/beam.smp" => <<0xFF, code::binary, 0>>}
        folder = Path.join(context.tmp_dir, inspect(inside?))
        {text, []} = collect(context.mix, release(folder, ["sample-1.0.0"], files))
        assert text =~ "contains zlib: Zlib [" == inside?
      end
    end
  end

  describe "the notices that hob_dev brings" do
    test "are those of the versions it is developed with" do
      tools =
        for line <- File.stream!(".tool-versions"),
            [tool, version] <- [String.split(line)],
            into: %{},
            do: {tool, version |> String.split("-otp") |> hd()}

      assert Runtime.versions() == %{otp: tools["erlang"], elixir: tools["elixir"]}
    end

    test "know every application of this Erlang and Elixir", %{mix: mix, tmp_dir: tmp} do
      erlang =
        for name <- File.ls!(:code.lib_dir()), name =~ ~r/\A[a-z_0-9]+-[\d.]+\z/, do: name

      assert Enum.count_until(erlang, 30) == 30

      elixir =
        for name <- ~w(eex elixir ex_unit iex logger mix), do: "#{name}-#{System.version()}"

      names = Enum.reject(erlang, &(&1 =~ ~r/\Aerts-/)) ++ elixir

      {text, warnings} = collect(mix, release(tmp, ["sample-1.0.0" | names]))
      refute text =~ "\nPackages\n"

      # A script in common_test's reports, a standard's text, and wxWidgets where it is compiled in.
      assert [common_test, megaco, wx] = warnings
      assert megaco =~ "H.248"
      assert common_test =~ "tablesorter"
      assert wx =~ "wxWidgets"
    end

    test "are all used, and are in hob_dev's own package" do
      folder = Application.app_dir(:hob_dev, "priv/notices")
      source = File.read!("lib/hob_dev/release/notices/runtime.ex")
      for file <- File.ls!(folder), do: assert(source =~ ~s("#{file}"), "#{file} isn't used")
      assert "priv/notices" in Mix.Project.config()[:package][:files]
    end

    test "give PCRE2 the licence that its own text names", %{mix: mix, tmp_dir: tmp} do
      file = Application.app_dir(:hob_dev, "priv/notices/pcre2.txt")

      [_line, licence] =
        Regex.run(~r/^\| SPDX-License-Identifier: \| (.+?) \|$/m, File.read!(file))

      {text, []} = collect(mix, release(tmp, ["sample-1.0.0"]))
      assert text =~ ~r/^    contains PCRE2 [\d.]+: #{licence} \[/m
    end

    test "are said to be another version's when they are", %{mix: mix, tmp_dir: tmp} do
      names = ~w(sample-1.0.0 elixir-1.99.0)
      release = release(tmp, names, %{"erts-99.0/bin/beam.smp" => ""})
      File.rm_rf!(Path.join(release, "erts-#{@erts}"))
      {text, [erlang, elixir]} = collect(mix, release)

      assert erlang =~ "The release has erts 99.0."
      assert elixir =~ "The release has Elixir 1.99.0."
      assert "erts 99.0" in named(text)
    end
  end

  describe "Text.compose/3" do
    # Words without a line break or a bracket, so that the text can be read back.
    defp words, do: string(?a..?z, min_length: 1, max_length: 6)

    defp items do
      item =
        fixed_map(%{
          name: words(),
          version: words(),
          licence: one_of([constant(nil), words()]),
          complete?: boolean(),
          texts: list_of({words(), words()}, max_length: 3),
          parts: constant([])
        })

      uniq_list_of(item, uniq_fun: &{&1.name, &1.version}, max_length: 8)
    end

    property "names each item once and has each text once, whatever order they come in" do
      check all(items <- items(), shuffled <- shuffle(items)) do
        text = Text.compose("app 1.0.0", [], [{"Packages", items}])
        assert Text.compose("app 1.0.0", [], [{"Packages", shuffled}]) == text

        assert named(text) == items |> Enum.map(&"#{&1.name} #{&1.version}") |> sort_names()

        [_list, texts] = String.split(text, "\nTEXTS\n")
        found = for [_all, body] <- Regex.scan(~r/=\n\n(\w+)\n/, texts), do: body
        given = for item <- items, {_title, body} <- item.texts, uniq: true, do: body
        assert Enum.sort(found) == Enum.sort(given)
      end
    end

    defp sort_names(names), do: Enum.sort_by(names, &(&1 |> String.split() |> List.to_tuple()))

    property "each number in the list leads to the text it was given for" do
      check all(items <- items()) do
        text = Text.compose("app 1.0.0", [], [{"Packages", items}])

        for item <- items, {_title, body} <- item.texts do
          [line] = Regex.run(~r/^- #{item.name} #{item.version}: .*$/m, text)
          numbers = for [_all, number] <- Regex.scan(~r/\[(\d+)\]/, line), do: number
          assert Enum.any?(numbers, &(text =~ ~r/^\[#{&1}\] .*\n=+\n\n#{body}\n/m))
        end
      end
    end
  end

  describe "Package" do
    test "knows a licence or notice by its name" do
      for name <-
            ~w(LICENSE LICENCE.txt License.md LICENSE-MIT MIT-LICENSE LICENSE.APL2 UNLICENSE) ++
              ~w(COPYING COPYING.LESSER COPYRIGHT NOTICE NOTICE.txt THIRD_PARTY_NOTICES.md) ++
              ~w(logo.png.license LICENSES/MIT.txt c/LICENSES/MIT.txt OFL.txt COPYING3 LICENSE2) ++
              ~w(ThirdPartyNotices.txt THIRD_PARTY.txt),
          do: assert(Package.licence_file?(name), name)

      for name <-
            ~w(THIRD-PARTY-NOTICES.txt README.md license.ex notice.js licensed.txt lib/copyist.md src/MIT.txt),
          do: refute(Package.licence_file?(name), name)
    end

    property "any bytes are UTF-8 text without carriage returns, or refused" do
      check all(bytes <- one_of([binary(), string(:printable), string([?a, ?\r, ?\n, 0xE9])])) do
        with {:ok, text} <- Package.plain(bytes) do
          assert String.valid?(text)
          refute text =~ "\r"
          assert Package.plain(text) == {:ok, text}
        end
      end
    end

    test "reads Latin-1 and Windows-1252, as older licences are written" do
      assert Package.plain("Copyright Jos" <> <<0xE9>>) == {:ok, "Copyright José"}

      assert Package.plain(<<0x93, "Acme", 0x94, " ", 0x97, " ", 0x80, 0x9F>>) ==
               {:ok, "“Acme” — €Ÿ"}

      assert Package.plain("Copyright" <> <<0x81>>) == :error
    end

    property "what isn't UTF-8 never becomes control characters" do
      check all(bytes <- list_of(integer(0x80..0xFF)), bytes = "a" <> :binary.list_to_bin(bytes)) do
        with false <- String.valid?(bytes), {:ok, text} <- Package.plain(bytes) do
          refute text =~ ~r/[\x{80}-\x{9F}]/u
        end
      end
    end

    # term/0 makes no improper lists.
    defp improper, do: maybe_improper_list_of(binary(), binary())

    property "metadata of any shape gives one line or nothing", %{tmp_dir: tmp} do
      check all(licences <- one_of([term(), improper()]), version <- term()) do
        entries = [{"version", version}, {"licenses", licences}]
        config = for entry <- entries, do: :io_lib.format("~0p.~n", [entry])
        File.write!(Path.join(tmp, "hex_metadata.config"), config)
        package = Package.read(tmp, [], Path.join(tmp, "none"), :all)
        refute (package.declared || "") =~ "\n"
        assert package.version == nil or is_binary(package.version)
      end
    end
  end
end
