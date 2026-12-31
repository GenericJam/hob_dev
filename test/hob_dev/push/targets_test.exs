defmodule HobDev.Push.TargetsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Push.Targets
  alias HobDev.TestSupport.{Files, PushGenerators}

  setup do
    %{dir: Files.temp_dir()}
  end

  defp target(key, port \\ 4051, last \\ 20) do
    %{address: {192, 168, 1, last}, port: port, fingerprint: String.duplicate(key, 64)}
  end

  property "a target is read back as it was kept", %{dir: dir} do
    byte = integer(0..255)
    v6 = map(list_of(integer(0..0xFFFF), length: 8), &List.to_tuple/1)

    check all(
            address <- one_of([tuple({byte, byte, byte, byte}), v6]),
            port <- integer(1..65_535),
            fingerprint <- PushGenerators.fingerprint(),
            name <- member_of(["a", "windows", "studio-pc_2"])
          ) do
      target = %{address: address, port: port, fingerprint: fingerprint}
      assert {:ok, ^name, _replaced?} = Targets.save(dir, name, "x", target)
      assert {:ok, %{^name => ^target}} = Targets.all(dir)
      Targets.delete(dir, name)
    end
  end

  property "a file with anything else in it is an error that names it", %{dir: dir} do
    json = fixed_map(%{address: string(:printable), fingerprint: string(:printable)})

    check all(text <- one_of([binary(), map(json, &JSON.encode!/1)])) do
      path = Path.join(dir, "target-windows.json")
      File.write!(path, text)
      assert Targets.all(dir) == {:error, {:damaged, path}}
    end
  end

  test "there are none before the first", %{dir: dir} do
    assert Targets.all(Path.join(dir, "nothing")) == {:ok, %{}}
    File.write!(Path.join(dir, "identity.json"), "not a target")
    assert Targets.all(dir) == {:ok, %{}}
  end

  test "without a name each gets one of its own, and keeps it", %{dir: dir} do
    assert Targets.save(dir, nil, "windows", target("a")) == {:ok, "windows", false}
    assert Targets.save(dir, nil, "windows", target("b")) == {:ok, "windows-2", false}
    # The same machine at another address, and with another app on another port.
    assert Targets.save(dir, nil, "windows", target("a", 4051, 99)) == {:ok, "windows", false}
    assert Targets.save(dir, nil, "windows", target("a", 4060)) == {:ok, "windows-3", false}

    {:ok, targets} = Targets.all(dir)
    assert targets["windows"].address == {192, 168, 1, 99}
    assert map_size(targets) == 3
  end

  test "a name goes to the new target, and a target has one name", %{dir: dir} do
    assert {:ok, "pc", false} = Targets.save(dir, "pc", "windows", target("a"))
    assert {:ok, "pc", true} = Targets.save(dir, "pc", "windows", target("b"))
    assert Targets.all(dir) == {:ok, %{"pc" => target("b")}}

    assert {:ok, "studio", false} = Targets.save(dir, "studio", "windows", target("b"))
    assert Targets.all(dir) == {:ok, %{"studio" => target("b")}}
  end

  test "a name can be a file's on every system, and typed" do
    for name <- ["windows", "studio-pc", "2", "a_b"], do: assert(Targets.name?(name))

    for name <- ["", "Windows", "a b", "../a", "-a", "a.b", "a\n", "ü", String.duplicate("a", 33)],
        do: refute(Targets.name?(name))
  end

  @tag skip: match?({:win32, _name}, :os.type()) && "Windows has no modes"
  test "the files are the owner's alone", %{dir: dir} do
    {:ok, "a", false} = Targets.save(dir, "a", "x", target("a"))
    assert Files.mode(Path.join(dir, "target-a.json")) == 0o600
  end
end
