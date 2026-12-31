defmodule Hob.DevServer.Launcher.Output do
  @moduledoc false
  # What a launched application printed: in pieces of a limited size, because a line may never end, and as
  # a command-line task shows it, with secrets masked.

  alias Hob.Inspector.Flow

  @max_bytes 16_384

  @typedoc "A line or, before the rest of a long one, a part of it: the text, and whether the line ends."
  @type piece :: {String.t(), boolean()}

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

  @doc "`lines` with `secrets` masked."
  @spec mask([String.t()], [String.t()]) :: [String.t()]
  def mask([], _secrets), do: []

  def mask(lines, secrets) do
    # The port that reads the output takes `\r\n` for the end of a line, as it does `\n`.
    as_read = Enum.map(secrets, &String.replace(&1, "\r\n", "\n"))
    lines |> Enum.join("\n") |> Flow.scrub_values(secrets ++ as_read) |> String.split("\n")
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
