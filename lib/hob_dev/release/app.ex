defmodule HobDev.Release.App do
  @moduledoc """
  What a packaged app is, shared by the Linux, macOS and Windows packagers.

  `release_dir` is what `mix release` wrote; `icons_dir` holds `icon.ico`, `icon.icns` and
  `hicolor/<N>x<N>/apps/<identifier>.png`, as `mix gpui.icon --platforms` writes them.
  """

  @enforce_keys [:name, :otp_app, :version, :identifier, :publisher, :release_dir, :icons_dir]
  defstruct @enforce_keys ++ [description: "", categories: [], homepage: nil]

  @typedoc """
  `name` is shown to people ("My Notes"), `otp_app` names the release and its executable
  ("my_notes"), `identifier` is reverse-DNS and never changes once shipped
  ("com.example.my-notes"), `categories` are freedesktop.org menu categories.
  """
  @type t :: %__MODULE__{
          name: String.t(),
          otp_app: String.t(),
          version: String.t(),
          identifier: String.t(),
          publisher: String.t(),
          release_dir: Path.t(),
          icons_dir: Path.t(),
          description: String.t(),
          categories: [String.t()],
          homepage: String.t() | nil
        }
end
