defmodule HobDev.TestSupport.Files do
  @moduledoc false

  import ExUnit.Callbacks

  @doc "A new directory under TMPDIR, removed when the test is over."
  def temp_dir do
    random = Base.url_encode64(:crypto.strong_rand_bytes(9))
    dir = Path.join(System.tmp_dir!(), "hob-dev-#{random}")
    File.mkdir!(dir)
    # A host refuses a directory its group can write to, which some systems make by default.
    File.chmod!(dir, 0o755)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  def mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)
end
