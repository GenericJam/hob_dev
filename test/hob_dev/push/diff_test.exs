defmodule HobDev.Push.DiffTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Push.Diff
  alias HobDev.TestSupport.PushGenerators

  test "sends what is new or changed and deletes what is gone" do
    old = %{"Same" => <<1::256>>, "Changed" => <<1::256>>, "Gone" => <<1::256>>}
    new = %{"Same" => <<1::256>>, "Changed" => <<2::256>>, "New" => <<1::256>>}
    assert Diff.compute(old, new) == %Diff{send: ["Changed", "New"], delete: ["Gone"]}
  end

  property "applying a diff to the old modules gives the new ones" do
    check all(old <- PushGenerators.manifest(), new <- PushGenerators.manifest()) do
      diff = Diff.compute(old, new)
      assert Diff.apply_to(old, diff.delete, Map.take(new, diff.send)) == new
    end
  end

  property "a diff has nothing the target already has, and no module twice" do
    check all(old <- PushGenerators.manifest(), new <- PushGenerators.manifest()) do
      %Diff{send: send, delete: delete} = Diff.compute(old, new)

      refute Enum.any?(send, &(old[&1] == new[&1]))
      assert Enum.all?(delete, &(is_map_key(old, &1) and not is_map_key(new, &1)))
      assert Enum.uniq(send ++ delete) == send ++ delete
      assert {Enum.sort(send), Enum.sort(delete)} == {send, delete}
    end
  end
end
