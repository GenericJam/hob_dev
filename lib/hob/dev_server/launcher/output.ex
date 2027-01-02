defmodule Hob.DevServer.Launcher.Output do
  @moduledoc false
  # What a launched application printed: in pieces of a limited size, because a line may never end, and as
  # a command-line task shows it, with secrets masked.

  alias Hob.Inspector.Flow

  @max_bytes 16_384
  @ansi ~r/\e\[[0-9;?]*[ -\/]*[@-~]/

  @typedoc "A line or, before the rest of a long one, a part of it: the text, and whether the line ends."
  @type piece :: {String.t(), boolean()}

  @doc """
  The pieces of `text` that are complete, and the rest, which is the start of a line. The port could
  read by lines, but keeps one to itself until it ends, and an application that hangs may have said why
  on it.
  """
  @spec read(binary()) :: {[piece()], binary()}
  def read(text) do
    {ended, [unended]} = text |> String.split("\n") |> Enum.split(-1)
    {parts, rest} = cut(unended)
    {Enum.flat_map(ended, &ended/1) ++ Enum.map(parts, &{&1, false}), rest}
  end

  defp ended(line) do
    {parts, rest} = line |> String.replace_suffix("\r", "") |> cut()
    Enum.map(parts, &{&1, false}) ++ [{rest, true}]
  end

  @doc """
  The parts of `line` that are full, and the rest, which more of the line can follow. The rest is empty
  only if the line is. No character is cut in two.
  """
  @spec cut(binary()) :: {[binary()], binary()}
  def cut(line) when byte_size(line) <= @max_bytes, do: {[], line}

  def cut(line) do
    size = @max_bytes - unfinished(binary_part(line, 0, @max_bytes))
    <<part::binary-size(^size), rest::binary>> = line
    {parts, rest} = cut(rest)
    {[part | parts], rest}
  end

  # How many bytes at the end of `part` are the start of a character that needs more of them.
  defp unfinished(part) do
    Enum.find(1..3, 0, fn count ->
      case binary_part(part, byte_size(part), -count) do
        <<0b110::3, _::5>> -> true
        <<0b1110::4, _::4, more::binary>> -> byte_size(more) < 2
        <<0b11110::5, _::3, more::binary>> -> byte_size(more) < 3
        _finished -> false
      end
    end)
  end

  @doc "`text` without colours and as UTF-8: every client gets that, and a program may print anything."
  @spec printable(binary()) :: String.t()
  def printable(text), do: text |> String.replace_invalid() |> String.replace(@ansi, "")

  @doc "`lines` with `secrets` masked."
  @spec mask([String.t()], [String.t()]) :: [String.t()]
  def mask([], _secrets), do: []

  def mask(lines, secrets), do: lines |> Enum.join("\n") |> scrub(secrets) |> String.split("\n")

  @doc """
  `text` with `secrets` masked. Where several overlap, all of it is one `[masked]`.

  The places are found in the text as it was given. `Flow.scrub_values/2` of hob 0.1.0-rc.1 replaces one
  secret after the other, and finds the next in the `[masked]` of the one before. It gets only what is
  between the places, where a later hob also finds a secret that is quoted or cut short.
  """
  @spec scrub(String.t(), [String.t()]) :: String.t()
  def scrub(text, secrets) do
    secrets = secrets |> Enum.flat_map(&forms/1) |> Enum.uniq() |> Enum.reject(&(&1 == ""))

    places = for secret <- secrets, place <- :binary.matches(text, secret), do: place

    text
    |> between(Enum.sort(places))
    |> Flow.scrub_values(secrets)
    |> Enum.join("[masked]")
  end

  # A secret as it was given, and as it is in lines that went through `read/1` and `printable/1`. One from
  # a file often ends in a line end, which the last line of a text doesn't have, and a mask would take
  # from any other. Spaces around it go too: `Crash` trims what it quotes.
  defp forms(secret) do
    read = String.replace(secret, "\r\n", "\n")
    Enum.map([secret, read, printable(read)], &String.trim/1)
  end

  # The parts of `text` outside the places, which are sorted and may overlap.
  defp between(text, places) do
    {parts, done} =
      Enum.reduce(places, {[], 0}, fn
        {at, size}, {[_ | _] = parts, done} when at <= done -> {parts, max(done, at + size)}
        {at, size}, {parts, done} -> {[binary_part(text, done, at - done) | parts], at + size}
      end)

    Enum.reverse(parts, [binary_part(text, done, byte_size(text) - done)])
  end

  @doc """
  The last `count` lines of `pieces`, with `secrets` masked first: a secret can have several lines, or
  be where a long line was cut, and half of it wouldn't be found. A long line is cut again.
  """
  @spec tail([piece()], pos_integer(), [String.t()]) :: [String.t()]
  def tail(pieces, count, secrets) do
    pieces
    |> Enum.chunk_while([], &whole_line/2, fn
      [] -> {:cont, []}
      unended -> {:cont, IO.iodata_to_binary(unended), []}
    end)
    |> mask(secrets)
    |> Enum.flat_map(fn line ->
      {parts, rest} = cut(line)
      parts ++ [rest]
    end)
    |> Enum.take(-count)
  end

  defp whole_line({text, false}, parts), do: {:cont, [parts | text]}
  defp whole_line({text, true}, parts), do: {:cont, IO.iodata_to_binary([parts | text]), []}
end
