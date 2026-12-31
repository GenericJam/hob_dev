defmodule Hob.DevServer.Launcher.OutputTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Hob.DevServer.Launcher.Output

  @max_bytes 16_384

  defp long(part) do
    gen all(start <- string(:ascii, max_length: 4), text <- part, times <- integer(0..40_000)) do
      start <> String.duplicate(text, div(times, byte_size(text)))
    end
  end

  property "the parts of a line are the line, none is too long, and no character is cut in two" do
    check all(
            line <-
              one_of([
                long(string(:printable, min_length: 1, max_length: 8)),
                long(binary(min_length: 1, max_length: 8))
              ])
          ) do
      {parts, rest} = Output.cut(line)

      assert IO.iodata_to_binary([parts, rest]) == line
      assert Enum.all?([rest | parts], &(byte_size(&1) <= @max_bytes))
      assert Enum.all?(parts, &(byte_size(&1) > @max_bytes - 4))
      if String.valid?(line), do: assert(Enum.all?([rest | parts], &String.valid?/1))
    end
  end

  property "a secret is masked where a long line was cut in the middle of it" do
    check all(before <- integer((@max_bytes - 10)..(@max_bytes + 1)), ended? <- boolean()) do
      {parts, rest} = Output.cut(String.duplicate("x", before) <> "hunter2 and more")
      pieces = Enum.map(parts, &{&1, false}) ++ [{rest, ended?}]
      shown = Output.tail(pieces, 10, ["hunter2"])

      assert Enum.join(shown) == String.duplicate("x", before) <> "[masked] and more"
    end
  end

  test "secrets are masked before the last lines are taken" do
    lines = for line <- ["got one", "two", "end"], do: {line, true}
    assert Output.tail(lines, 2, ["one\r\ntwo"]) == ["got [masked]", "end"]
  end

  test "of a line that never ends, only the last parts are shown" do
    parts = List.duplicate({String.duplicate("x", @max_bytes), false}, 50)
    assert [last, last] = Output.tail(parts, 2, ["hunter2"])
    assert byte_size(last) == @max_bytes
  end

  test "no output has no lines" do
    assert Output.mask([], ["one"]) == []
    assert Output.tail([], 2, []) == []
  end
end
