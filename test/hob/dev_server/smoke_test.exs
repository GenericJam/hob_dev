defmodule Hob.DevServer.SmokeTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import HobDev.Release.TestSupport, only: [read_xml!: 1, representable: 1, xml_values: 2]

  alias Hob.DevServer.Smoke

  @moduletag :tmp_dir

  setup_all do
    Mix.ensure_application!(:xmerl)
    :ok
  end

  # A character each parser has its own idea of, one XML can't hold, or half of one.
  defp awkward_bytes do
    [
      binary(max_length: 20),
      string(:printable, max_length: 10),
      member_of(["\0", "\e", "\r\n", "\uFFFD", "\uFFFE", "\uFFFF", <<0xE9>>, "é", "]]>", "<&\">"])
    ]
    |> one_of()
    |> list_of(max_length: 6)
    |> map(&Enum.join/1)
  end

  property "whatever the error, name and trace are, the JUnit report is XML that has the error" do
    check all([error, name, trace] <- list_of(awkward_bytes(), length: 3)) do
      results = [
        %{name: name, file: name <> ".json", status: :failed, error: error, trace: trace},
        %{name: "step", file: "step.json", status: :failed, report: failed_report(error)}
      ]

      root = results |> Smoke.junit() |> read_xml!()
      written = error |> String.replace_invalid("?") |> representable()

      assert [asked, step] =
               for(
                 n <- 1..2,
                 do: root |> xml_values("//testcase[#{n}]/failure/text()") |> Enum.join()
               )

      assert asked =~ "the app couldn't run it: " <> written
      assert step =~ "step 1 (click {}) failed: " <> written
    end
  end

  defp failed_report(error) do
    failed = %{"index" => 1, "cmd" => "click", "error" => error}
    %{"passed" => false, "failed" => failed, "health" => %{"findings" => []}}
  end

  test "bytes of an error that aren't UTF-8 are a question mark in the JUnit report" do
    result = %{
      name: "caf\xE9",
      file: "a.json",
      status: :failed,
      error: "no caf\xE9\0 \uFFFF& here"
    }

    xml = Smoke.junit([result])

    assert String.valid?(xml)
    assert xml =~ ~s(name="caf?")
    assert xml =~ "no caf? &amp; here</failure>"
  end

  # The levels as hob 0.1.0-rc.1 masks them with a secret that is a part of one.
  test "a flow fails on a level nobody knows, but not if its health wasn't checked" do
    flow = fn checked, level ->
      health = %{"checked" => checked, "findings" => [%{"level" => level, "message" => "said"}]}
      report = %{"passed" => true, "health" => health, "executed" => 1, "steps" => 1}
      status = if Smoke.passed?(report), do: :passed, else: :failed
      result = %{name: "f", file: "f.json", status: status, report: report}
      [_header, line] = Smoke.summary_lines([result])
      {status, line =~ "not checked"}
    end

    assert flow.(true, "[masked]") == {:failed, false}
    assert flow.(true, "warning") == {:passed, false}
    assert flow.(false, "[masked]te") == {:passed, true}
    assert flow.(false, "failure") == {:failed, false}
  end

  test "slugs are never dots or paths" do
    for name <- [".", "..", "../..", "/", "a/../b", "", "  "] do
      slug = Smoke.slug(name)
      assert slug =~ ~r/\A[a-z0-9_-]+\z/, "#{inspect(name)} gave #{inspect(slug)}"
    end

    assert Smoke.slug("Save Profile!") == "save-profile"
  end

  test "trace directories stay strictly inside the artifacts root, one per flow file",
       %{tmp_dir: root} do
    for name <- [".", "..", "../../etc", "save profile"] do
      dir = Smoke.trace_dir(root, "/flows/x.json", name, 1)
      assert Path.dirname(dir) == root
    end

    assert Smoke.trace_dir(root, "/flows/a.json", "save profile", 1) !=
             Smoke.trace_dir(root, "/flows/b.json", "save-profile", 1)

    assert Smoke.trace_dir(root, "/f.json", "x", 2) =~ ~r/-attempt-2\z/
  end

  test "only directories inside the root are removed", %{tmp_dir: root} do
    inside = Path.join(root, "flow-1234")
    File.mkdir_p!(inside)
    assert :ok = Smoke.remove_inside!(root, inside)
    refute File.exists?(inside)

    for outside <- [root, Path.join(root, ".."), Path.dirname(root), "/"] do
      assert_raise ArgumentError, ~r/refusing to delete/, fn ->
        Smoke.remove_inside!(root, outside)
      end
    end

    assert File.dir?(root)
  end

  test "a flow named and also found in a directory given runs once", %{tmp_dir: root} do
    file = Path.join(root, "save.json")
    File.write!(file, "{}")
    File.write!(Path.join(root, "edit.json"), "{}")

    assert {:ok, files} =
             Smoke.flow_files(
               [root, file, Path.join([root, "..", Path.basename(root), "save.json"])],
               "smoke"
             )

    assert Enum.map(files, &Path.basename/1) == ["edit.json", "save.json"]
  end

  describe "parallel jobs" do
    # Each run reports to the test and waits for its go, so the test decides the order
    # they finish in.
    defp gated(test) do
      fn item, worker ->
        send(test, {:started, item, worker, self()})

        receive do
          {:go, result} -> {result, worker}
        end
      end
    end

    defp release(item, result) do
      assert_receive {:started, ^item, worker, pid}, 5_000
      send(pid, {:go, result})
      worker
    end

    test "results come back in the flows' order whatever order they finish in" do
      test = self()
      run = Task.async(fn -> Smoke.parallel([:a, :b, :c], [1, 2], gated(test)) end)

      # Two run at once; the second finishes first and its job takes the third.
      assert_receive {:started, :a, _, a}, 5_000
      assert_receive {:started, :b, _, b}, 5_000
      send(b, {:go, "b done"})
      release(:c, "c done")
      send(a, {:go, "a done"})

      assert Task.await(run) == ["a done", "b done", "c done"]
    end

    test "every flow runs once, and a job keeps what its last run handed back" do
      run = fn item, {job, ran} -> {{item, job, ran}, {job, ran ++ [item]}} end
      results = Smoke.parallel(Enum.to_list(1..8), [{:one, []}, {:two, []}], run)

      assert Enum.map(results, &elem(&1, 0)) == Enum.to_list(1..8)

      # Each run of a job saw exactly the items that job ran before it.
      for {_job, runs} <- Enum.group_by(results, &elem(&1, 1)) do
        runs = Enum.sort_by(runs, &length(elem(&1, 2)))
        items = Enum.map(runs, &elem(&1, 0))

        for {{_item, _job, ran}, n} <- Enum.with_index(runs),
            do: assert(ran == Enum.take(items, n))
      end
    end

    test "with fail-fast nothing starts after a failure; the rest are not run" do
      test = self()

      run =
        Task.async(fn ->
          Smoke.parallel([:ok, :bad, :later, :last], [:job], gated(test),
            fail_fast: true,
            failed?: &(&1 == :failed),
            not_run: &{:not_run, &1}
          )
        end)

      release(:ok, :passed)
      release(:bad, :failed)
      assert Task.await(run) == [:passed, :failed, {:not_run, :later}, {:not_run, :last}]
      refute_received {:started, :later, _, _}
    end

    test "a run that raises is reported as that flow's result; the job goes on" do
      run = fn
        :boom, _worker -> raise "app unreachable"
        item, worker -> {item, worker}
      end

      crashed = fn item, message -> {:crashed, item, message} end

      assert Smoke.parallel([:boom, :fine], [:job], run, crashed: crashed) ==
               [{:crashed, :boom, "app unreachable"}, :fine]
    end

    test "each job gets data directories of its own", %{tmp_dir: root} do
      one = Smoke.job_env(root, 1)
      two = Smoke.job_env(root, 2)

      assert one["HOB_SMOKE_JOB"] == "1"
      assert File.dir?(one["HOB_SMOKE_DATA_DIR"]) and File.dir?(one["TMPDIR"])

      for key <- ~w(HOB_SMOKE_DATA_DIR XDG_DATA_HOME XDG_CONFIG_HOME XDG_CACHE_HOME TMPDIR),
          do: refute(one[key] == two[key])
    end

    test "the summary names the job that ran each flow; a single run has no job column" do
      results = [
        %{name: "save", file: "save.json", status: :passed, attempts: 1, job: 2, report: %{}},
        %{name: "edit", file: "edit.json", status: :not_run}
      ]

      [header, save, edit] = Smoke.summary_lines(results)
      assert header =~ ~r/^job\s+flow\s+status/
      assert save =~ ~r/^2\s+save\s+passed/
      assert edit =~ ~r/^-\s+edit\s+not_run/

      [single | _] = Smoke.summary_lines([Map.delete(hd(results), :job)])
      assert single =~ ~r/^flow\s+status/
      assert {:error, ["edit: not run (--fail-fast)"]} = Smoke.verdict(results)
    end

    test "flows that share a name are told apart by their paths, also with one basename" do
      results = [
        %{name: "save", file: "smoke/a/save.json", status: :passed, attempts: 1, report: %{}},
        %{name: "save", file: "smoke/b/save.json", status: :not_run},
        %{name: "edit", file: "smoke/b/edit_profile.json", status: :passed, report: %{}}
      ]

      [_header, first, copy, edit] = Smoke.summary_lines(results)
      assert first =~ ~r/^save \(smoke\/a\/save.json\)\s+passed/
      assert copy =~ ~r/^save \(smoke\/b\/save.json\)\s+not_run/
      # A name no other flow has stays alone.
      assert edit =~ ~r/^edit\s+passed/

      assert {:error, ["save (smoke/b/save.json): not run (--fail-fast)"]} =
               Smoke.verdict(results)
    end
  end
end
