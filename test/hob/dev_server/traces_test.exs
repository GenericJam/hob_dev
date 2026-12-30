defmodule Hob.DevServer.TracesTest do
  use ExUnit.Case, async: false

  alias Hob.DevServer.Traces
  alias Hob.Inspector.Trace

  # `root/0` can be moved only on Linux; elsewhere this would write into the user's cache.
  @moduletag skip: not match?({:unix, :linux}, :os.type()) && "Trace.root() is the user's own"

  setup do
    cache = System.fetch_env!("XDG_CACHE_HOME")
    System.put_env("XDG_CACHE_HOME", HobDev.TestSupport.Files.temp_dir())
    on_exit(fn -> System.put_env("XDG_CACHE_HOME", cache) end)
    %{root: Trace.root()}
  end

  test "a folder in the default place is a trace, but not one above it", %{root: root} do
    trace = Path.join(root, "one")
    File.mkdir_p!(trace)

    for dir <- [trace, root, Path.dirname(root)],
        do: File.write!(Path.join(dir, "trace.jsonl"), "")

    assert Traces.lookup(Traces.id(trace)) == {:ok, trace}

    link = Path.join(root, "link")
    File.ln_s!(trace, link)
    assert Enum.map(Traces.list(), & &1.dir) == [trace]

    for dir <- [link, root <> "/..", root <> "/.", trace <> "/../..", root] do
      assert {dir, Traces.lookup(Base.url_encode64(dir, padding: false))} == {dir, :error}
    end
  end
end
