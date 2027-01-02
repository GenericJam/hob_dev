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

  property "text read in any chunks gives the lines it has" do
    letters = string([?a, ?\r, ?\n, ?é], max_length: 30)

    check all(chunks <- list_of(letters, max_length: 6), long <- integer(0..40_000)) do
      chunks = [String.duplicate("x", long) | chunks]

      {pieces, rest} =
        Enum.reduce(chunks, {[], ""}, fn chunk, {pieces, rest} ->
          {more, rest} = Output.read(rest <> chunk)
          {pieces ++ more, rest}
        end)

      read = Enum.map_join(pieces, fn {text, ends?} -> if ends?, do: text <> "\n", else: text end)
      assert read <> rest == chunks |> Enum.join() |> String.replace("\r\n", "\n")
      refute rest =~ "\n"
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

  # Few letters, those of the mask among them, so that secrets are often in the text, overlap and
  # hold each other.
  defp few_letters(options), do: string([?a, ?m, ?s, ?k, ?\n], options)

  property "no secret is left outside a mask, and there is no more than a mask for each place" do
    check all(
            text <- few_letters(max_length: 60),
            secrets <- list_of(few_letters(max_length: 4), max_length: 4)
          ) do
      masked = Output.scrub(text, secrets)
      parts = String.split(masked, "[masked]")
      secrets = secrets |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

      for part <- parts, secret <- secrets, do: refute(part =~ secret)
      if not String.contains?(text, secrets), do: assert(masked == text)

      # What is left is the text, in its order, less a place of one letter or more for each mask.
      left = Regex.compile!("\\A" <> Enum.map_join(parts, ".+", &Regex.escape/1) <> "\\z", "s")
      assert text =~ left
    end
  end

  property "a secret is masked however a line shows it" do
    part =
      one_of([string([?p, ?w], min_length: 1), member_of(["\r", "\n", "é", "\e[1m", <<255>>])])

    check all(
            parts <- list_of(part, min_length: 1, max_length: 6),
            secret = Enum.join(parts),
            before <- member_of(["", "1", "1\n", "1\r\n", "\e[2m"]),
            ended <- member_of(["", "1", "\n", "\r\n", "\e[0m\r\n1"])
          ) do
      {pieces, rest} = Output.read(before <> secret <> ended)
      pieces = for {text, ends?} <- pieces ++ [{rest, false}], do: {Output.printable(text), ends?}
      shown = pieces |> Output.tail(20, [secret]) |> Enum.join("\n")
      refute String.replace(shown, "[masked]", "") =~ ~r/[pwé]/
    end
  end

  test "a secret is masked without its line end, its colours and its bytes that aren't UTF-8" do
    for secret <- ["pw\r", "pw\n", "pw\r\n", "\e[1mpw", <<"p", 255, "w\n">>, "pw \n"] do
      assert Output.mask(["got " <> Output.printable(String.trim(secret))], [secret]) == [
               "got [masked]"
             ]
    end
  end

  test "an empty secret masks nothing, and a mask isn't masked again" do
    assert Output.mask(["hello world"], [""]) == ["hello world"]
    assert Output.mask(["cat"], ["a"]) == ["c[masked]t"]
    assert Output.mask(["ab", "secret2"], ["a", "ab", "ab"]) == ["[masked]", "secret2"]
    assert Output.mask(["abcde abc"], ["abc", "cde"]) == ["[masked] [masked]"]
  end

  test "a mask leaves the line end that a secret has" do
    lines = [{"got pw", true}, {"and more", true}]
    assert Output.tail(lines, 5, ["pw\n"]) == ["got [masked]", "and more"]
    assert Output.tail(lines, 5, ["\n", "\e[0m\n"]) == ["got pw", "and more"]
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
