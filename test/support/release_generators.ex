defmodule HobDev.ReleaseGenerators do
  @moduledoc false

  use ExUnitProperties

  alias HobDev.Release.App

  @spec otp_app_name() :: StreamData.t(String.t())
  def otp_app_name do
    gen all(
          first <- StreamData.string(?a..?z, length: 1),
          rest <- StreamData.string([?a..?z, ?0..?9, ?_], min_length: 1, max_length: 20)
        ) do
      first <> rest
    end
  end

  @spec identifier() :: StreamData.t(String.t())
  def identifier do
    segment =
      StreamData.string([?a..?z, ?A..?Z, ?0..?9, ?-, ?_], min_length: 1, max_length: 12)

    gen all(segments <- StreamData.list_of(segment, min_length: 2, max_length: 4)) do
      Enum.join(segments, ".")
    end
  end

  @spec version() :: StreamData.t(String.t())
  def version do
    gen all(
          major <- StreamData.integer(0..20),
          minor <- StreamData.integer(0..50),
          patch <- StreamData.integer(0..99)
        ) do
      "#{major}.#{minor}.#{patch}"
    end
  end

  @spec glibc_version() :: StreamData.t(String.t())
  def glibc_version do
    gen all(
          major <- StreamData.integer(2..3),
          minor <- StreamData.integer(0..45),
          patch <- StreamData.one_of([StreamData.constant(nil), StreamData.integer(0..9)])
        ) do
      if patch, do: "#{major}.#{minor}.#{patch}", else: "#{major}.#{minor}"
    end
  end

  @spec desktop_text() :: StreamData.t(String.t())
  def desktop_text do
    StreamData.string(
      [?a..?z, ?A..?Z, ?0..?9, ?\s, ?\t, ?\n, ?\r, ?\\, ?%, ?", ?', ?$, ?`, ?|, ?&],
      max_length: 40
    )
  end

  @spec sample_app(keyword()) :: App.t()
  def sample_app(overrides \\ []) do
    attrs =
      Keyword.merge(
        [
          name: "My Notes",
          otp_app: "my_notes",
          version: "1.2.3",
          identifier: "com.example.my-notes",
          publisher: "Example Co <maintainers@example.com>",
          release_dir: "/tmp/release",
          icons_dir: "/tmp/icons",
          description: "Quick local notes.\n\nStores notes in SQLite without cloud sync.",
          categories: ["Office", "Utility"],
          homepage: "https://example.com/my-notes"
        ],
        overrides
      )

    struct!(App, attrs)
  end
end
