defmodule HobDev.Push.DiffTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Push.{Diff, Manifest}
  alias HobDev.TestSupport.PushGenerators

  test "apply_diff reports missing entries for modules listed in send" do
    old = Manifest.new(%{})
    entry = %{hash: String.duplicate("a", 64), raw_hash: String.duplicate("b", 64), md5: String.duplicate("c", 32), size: 1, app: "demo", loads_nif: false}
    new = Manifest.new(%{"Elixir.A" => entry})
    diff = Diff.compute(old, new)

    assert {:error, {:missing_entries, ["Elixir.A"]}} = Diff.apply_diff(old, diff, %{})
  end

  property "applying a diff to the old manifest gives the new manifest" do
    check all old <- PushGenerators.manifest(),
              new <- PushGenerators.manifest() do
      diff = Diff.compute(old, new)
      sent = Map.take(new.modules, diff.send)
      assert {:ok, ^new} = Diff.apply_diff(old, diff, sent)
    end
  end

  property "send and delete are sorted, disjoint, and exclude unchanged modules" do
    check all old <- PushGenerators.manifest(),
              new <- PushGenerators.manifest() do
      diff = Diff.compute(old, new)
      send_set = MapSet.new(diff.send)
      delete_set = MapSet.new(diff.delete)

      assert diff.send == Enum.sort(diff.send)
      assert diff.delete == Enum.sort(diff.delete)
      assert MapSet.disjoint?(send_set, delete_set)
      assert Enum.all?(diff.send, &(Map.get(old.modules, &1)[:hash] != new.modules[&1].hash))
    end
  end

  property "diffing a manifest against itself is empty" do
    check all manifest <- PushGenerators.manifest() do
      diff = Diff.compute(manifest, manifest)
      assert Diff.empty?(diff)
    end
  end
end
