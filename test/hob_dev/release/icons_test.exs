defmodule HobDev.Release.IconsTest do
  use ExUnit.Case, async: true

  import HobDev.Release.TestSupport, only: [write_tree!: 2]

  alias HobDev.Release.Icons

  @moduletag :tmp_dir

  @id "com.example.notes"
  @made %{
    linux: "hicolor/48x48/apps/#{@id}.png",
    macos: "icon.icns",
    windows: "icon.ico"
  }

  setup %{tmp_dir: root} do
    files = Map.new(Map.values(@made), &{Path.join(Icons.folder(), &1), "icon"})
    write_tree!(root, Map.put(files, "priv/branding/icon.png", "png"))
    for {path, _icon} <- files, do: File.touch!(Path.join(root, path), 1_000_000)
    File.touch!(Path.join(root, "priv/branding/icon.png"), 1_000_000)
    :ok
  end

  test "icons as new as their picture are fine", %{tmp_dir: root} do
    for system <- Map.keys(@made), do: assert(Icons.problems(system, root, @id) == [])
  end

  test "each system needs its own icons only", %{tmp_dir: root} do
    for {system, file} <- @made do
      path = Path.join([root, Icons.folder(), file])
      File.rename!(path, path <> ".away")
      assert [sentence] = Icons.problems(system, root, @id)
      assert sentence =~ "mix hob.icon --platforms"
      others = Map.keys(@made) -- [system]
      for other <- others, do: assert(Icons.problems(other, root, @id) == [])
      File.rename!(path <> ".away", path)
    end
  end

  test "on Linux they have the app's identifier, when it is known", %{tmp_dir: root} do
    assert [sentence] = Icons.problems(:linux, root, "com.example.other")
    assert sentence =~ "named com.example.other.png"
    assert Icons.problems(:linux, root, nil) == []
  end

  test "icons older than either picture have to be made again", %{tmp_dir: root} do
    small = Path.join(root, "priv/branding/icon-small.png")
    File.write!(small, "png")

    for picture <- [small, Path.join(root, "priv/branding/icon.png")] do
      # Of the same moment, as after git clone.
      File.touch!(picture, 1_000_002)
      File.touch!(small, 1_000_002)
      for system <- Map.keys(@made), do: assert(Icons.problems(system, root, @id) == [])

      File.touch!(picture, 1_000_003)

      for system <- Map.keys(@made) do
        assert [sentence] = Icons.problems(system, root, @id)
        assert sentence =~ "older than the picture"
      end

      File.touch!(picture, 1_000_000)
    end
  end

  test "icons that didn't change when the others were made again don't count", %{tmp_dir: root} do
    # As git pull leaves them: only what differs is written.
    small = "priv/branding/generated/hicolor/16x16/apps/#{@id}.png"
    write_tree!(root, %{small => "new", "priv/branding/icon-small.png" => "new"})
    assert Icons.problems(:linux, root, @id) == []
  end

  test "a new project's picture gets a warning, and any other doesn't", %{tmp_dir: root} do
    # A copy of the one in hob_new.
    picture = File.read!(Path.expand("../../support/new_project_icon.png", __DIR__))
    write_tree!(root, %{"priv/branding/icon.png" => picture})
    assert [sentence] = Icons.warnings(root)
    assert sentence =~ "mix hob.icon --source PATH --platforms"

    write_tree!(root, %{"priv/branding/icon.png" => picture <> "\0"})
    assert Icons.warnings(root) == []

    File.rm!(Path.join(root, "priv/branding/icon.png"))
    assert Icons.warnings(root) == []
  end

  test "without a picture there is one thing to do, not two", %{tmp_dir: root} do
    File.rm_rf!(Path.join(root, "priv"))

    for system <- Map.keys(@made) do
      assert [sentence] = Icons.problems(system, root, @id)
      assert sentence =~ "mix hob.icon --source PATH --platforms"
    end
  end
end
