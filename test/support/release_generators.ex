defmodule HobDev.ReleaseGenerators do
  @moduledoc false

  use ExUnitProperties

  alias HobDev.Release.App

  # What quoting, escaping and line-based formats stumble over.
  @awkward ~c| '"`$&;<>()[]{}*?!#~^,:@+-_.\\%=\t| ++ ~c"abzABZ019éß日本"

  @doc "One line that a person could give as a name or a publisher."
  @spec line() :: StreamData.t(String.t())
  def line do
    (@awkward -- [?\t])
    |> StreamData.string(min_length: 1, max_length: 30)
    |> StreamData.filter(&(String.trim(&1) != ""))
  end

  @doc "A description: several lines, blank ones among them."
  @spec text() :: StreamData.t(String.t())
  def text do
    [StreamData.constant(""), line(), StreamData.string(@awkward, max_length: 20)]
    |> StreamData.one_of()
    |> StreamData.list_of(max_length: 8)
    |> StreamData.map(&Enum.join(&1, "\n"))
  end

  @doc "The name of a folder that install.sh accepts."
  @spec folder_name() :: StreamData.t(String.t())
  def folder_name do
    (@awkward -- [?\t, ?%, ?=, ?\\])
    |> StreamData.string(min_length: 1, max_length: 20)
    |> StreamData.filter(&(&1 not in [".", ".."]))
  end

  @doc "A semantic version whose pre-release part, if it has one, is written as people do."
  @spec version() :: StreamData.t(String.t())
  def version do
    gen all(
          numbers <- StreamData.list_of(StreamData.integer(0..12), length: 3),
          stage <- StreamData.member_of(["", "-alpha", "-beta", "-dev", "-rc"]),
          count <- StreamData.list_of(StreamData.integer(0..12), max_length: 2)
        ) do
      Enum.join(numbers, ".") <>
        if(stage == "", do: "", else: Enum.join([stage | count], "."))
    end
  end

  @spec sample_app(keyword()) :: App.t()
  def sample_app(overrides \\ []) do
    struct!(
      %App{
        name: "My Notes",
        otp_app: "my_notes",
        version: "1.2.0-rc.1",
        identifier: "com.example.my-notes",
        publisher: "Example Co <hello@example.com>",
        release_dir: "/nowhere/release",
        icons_dir: "/nowhere/icons",
        description: "Keeps short notes.\n\nNotes stay on this computer.",
        categories: ["Office"],
        homepage: "https://example.com/my-notes"
      },
      overrides
    )
  end
end
