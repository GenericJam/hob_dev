defmodule HobDev.Host.TrustTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Host.Trust
  alias HobDev.TestSupport.{Files, PushGenerators}

  @client String.duplicate("bb", 32)
  @no_modes match?({:win32, _name}, :os.type()) && "Windows has no modes"

  setup do
    dir = Path.join(Files.temp_dir(), "trusted")
    :ok = Trust.prepare(dir)
    %{dir: dir}
  end

  @tag skip: @no_modes
  test "makes its directory for the owner alone", %{dir: dir} do
    assert Files.mode(dir) == 0o700
  end

  test "has nobody in it at first", %{dir: dir} do
    assert Trust.peers(dir) == {:ok, %{}}
    refute Trust.trusted?(dir, @client)
  end

  property "trusts those that were added and not forgotten since" do
    # Few keys, so that some are forgotten and added again.
    keys = for digit <- ~w(a b c), do: String.duplicate(digit, 64)

    step =
      one_of([{constant(:forget), member_of(keys)}, {PushGenerators.label(), member_of(keys)}])

    check all(steps <- list_of(step, max_length: 12), max_runs: 15) do
      dir = Path.join(Files.temp_dir(), "trusted")
      :ok = Trust.prepare(dir)

      expected =
        Enum.reduce(steps, %{}, fn
          {:forget, key}, peers ->
            assert Trust.forget(dir, key) == :ok
            Map.delete(peers, key)

          {label, key}, peers ->
            assert Trust.add(dir, key, label) == :ok
            Map.put(peers, key, label)
        end)

      assert Trust.peers(dir) == {:ok, expected}
      for key <- keys, do: assert(Trust.trusted?(dir, key) == is_map_key(expected, key))
    end
  end

  test "a file that isn't as it was written trusts nobody", %{dir: dir} do
    for bytes <- ["", "two\nlines", <<255>>, String.duplicate("a", 65)] do
      File.write!(Path.join(dir, @client), bytes)
      refute Trust.trusted?(dir, @client)
    end

    File.write!(Path.join(dir, "README"), "laptop")
    # Another key than the one above: where case makes no difference, it would be the same file.
    File.write!(Path.join(dir, String.duplicate("C", 64)), "laptop")
    assert Trust.peers(dir) == {:ok, %{}}
  end

  test "only the name of a key can be asked for or forgotten", %{dir: dir} do
    outside = Path.join(Path.dirname(dir), "identity.json")
    File.write!(outside, "laptop")

    refute Trust.trusted?(dir, "../identity.json")
    assert Trust.forget(dir, "../identity.json") == :ok
    assert File.exists?(outside)
  end

  test "a key that can't be forgotten is an error, and still trusted", %{dir: dir} do
    :ok = Trust.add(dir, @client, "laptop")

    assert Files.while_unwritable(dir, fn -> Trust.forget(dir, @client) end) ==
             {:error, :eacces}

    assert Trust.trusted?(dir, @client)
  end

  @tag skip: @no_modes
  test "a directory that others can write to is refused", %{dir: dir} do
    for mode <- [0o720, 0o702, 0o777] do
      File.chmod!(dir, mode)
      assert Trust.prepare(dir) == {:error, {:open_to_others, dir}}
    end

    # Reading it is no harm: fingerprints aren't secret.
    File.chmod!(dir, 0o755)
    assert Trust.prepare(dir) == :ok
  end

  # Whoever can write there could put a directory of their own in the place of this one.
  @tag skip: @no_modes
  test "a directory inside one that others can write to is refused", %{dir: dir} do
    parent = Path.dirname(dir)
    deeper = Path.join([dir, "one", "two"])
    File.mkdir_p!(deeper)
    File.chmod!(deeper, 0o700)
    File.chmod!(Path.dirname(deeper), 0o700)

    for mode <- [0o757, 0o777] do
      File.chmod!(parent, mode)
      assert Trust.prepare(dir) == {:error, {:open_to_others, parent}}
      assert Trust.prepare(deeper) == {:error, {:open_to_others, parent}}
    end

    # As /tmp is, where others can't move what isn't theirs, and as many systems make every directory.
    # `File.chmod/2` can't set the sticky bit.
    for mode <- ["1777", "775"] do
      {_output, 0} = System.cmd("chmod", [mode, parent])
      assert Trust.prepare(deeper) == :ok
    end
  end
end
