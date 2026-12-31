defmodule Hob.DevServer.Launcher.Output do
  @moduledoc false
  # What a launched application printed, as a command-line task shows it. The secrets are masked
  # before the last lines are taken: one can have several, and half of it wouldn't be found.

  alias Hob.Inspector.Flow

  @doc "`lines` with `secrets` masked."
  @spec mask([String.t()], [String.t()]) :: [String.t()]
  def mask([], _secrets), do: []

  def mask(lines, secrets) do
    # The port that reads the output takes `\r\n` for the end of a line, as it does `\n`.
    as_read = Enum.map(secrets, &String.replace(&1, "\r\n", "\n"))
    lines |> Enum.join("\n") |> Flow.scrub_values(secrets ++ as_read) |> String.split("\n")
  end

  @doc "The last `count` of `lines`, with `secrets` masked."
  @spec tail([String.t()], pos_integer(), [String.t()]) :: [String.t()]
  def tail(lines, count, secrets), do: lines |> mask(secrets) |> Enum.take(-count)
end
