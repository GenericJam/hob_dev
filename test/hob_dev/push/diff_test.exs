defmodule HobDev.Push.DiffTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Push.Diff
  alias HobDev.TestSupport.PushGenerators

  test "sends what is new or changed and deletes what is gone" do
    old = Map.new(~w(Same Changed Gone Built), &{&1, <<1::256>>})
    new = %{"Same" => <<1::256>>, "Changed" => <<2::256>>, "New" => <<1::256>>}

    # What the target built itself would be loaded from its file again.
    assert Diff.compute(old, new, ["Same", "Built"]) ==
             %Diff{send: ["Changed", "New"], delete: ["Gone"], left: ["Built"]}
  end

  property "applying a diff to the old modules gives the new ones, and those that are left" do
    check all(
            old <- PushGenerators.manifest(),
            new <- PushGenerators.manifest(),
            built <- list_of(PushGenerators.module_name())
          ) do
      diff = Diff.compute(old, new, built)
      applied = Diff.apply_to(old, diff.delete, Map.take(new, diff.send))
      assert Map.drop(applied, diff.left) == new
      assert Enum.sort(Map.keys(applied)) == Enum.sort(Map.keys(new) ++ diff.left)
    end
  end

  property "a diff has nothing the target already has, and no module twice" do
    check all(
            old <- PushGenerators.manifest(),
            new <- PushGenerators.manifest(),
            built <- list_of(PushGenerators.module_name())
          ) do
      %Diff{send: send, delete: delete, left: left} = Diff.compute(old, new, built)

      refute Enum.any?(send, &(old[&1] == new[&1]))
      assert Enum.all?(delete ++ left, &(is_map_key(old, &1) and not is_map_key(new, &1)))
      assert Enum.all?(left, &(&1 in built)) and not Enum.any?(delete, &(&1 in built))
      assert Enum.uniq(send ++ delete ++ left) == send ++ delete ++ left
      assert {Enum.sort(send), Enum.sort(delete)} == {send, delete}
    end
  end
end
