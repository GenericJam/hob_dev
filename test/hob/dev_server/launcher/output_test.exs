defmodule Hob.DevServer.Launcher.OutputTest do
  use ExUnit.Case, async: true

  alias Hob.DevServer.Launcher.Output

  test "secrets are masked before the last lines are taken" do
    assert Output.tail(["got one", "two", "end"], 2, ["one\r\ntwo"]) == ["got [masked]", "end"]
  end

  test "no output has no lines" do
    assert Output.mask([], ["one"]) == []
    assert Output.tail([], 2, []) == []
  end
end
