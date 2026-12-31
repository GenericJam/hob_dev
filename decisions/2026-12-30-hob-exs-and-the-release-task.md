# One command makes the packages, and hob.exs has what no other file has

- Date: 2026-12-30
- Status: accepted

## Context

Each packager takes an app's facts and a finished release. An author needed three pages and a script of
their own to call one. `mix hob.release` does it, and had to get the facts from somewhere. A fact that is
written down twice ends up different in the two places: an app whose id in the menu entry isn't that of
its window has no icon in the dock.

hob_dev is `only: :dev`, so its tasks run in `:dev`, while people get the production release.

## Decision

- **Each fact has one place.** The name and id are the app's `identity/0`, which its windows use. The
  version, description and homepage are in `mix.exs`. `hob.exs` has only what neither knows: the
  publisher, menu categories, and options for each system. There is no way to override one from another.
- **`hob.exs` is modelled on mob's `mob.exs`:** Elixir's `Config`, under `config :hob_dev`. It can read
  the environment, for what differs between machines. It isn't in `config/config.exs`, which the app
  itself would carry.
- **It takes only what a packager has an option for,** and refuses the rest by name. A misspelled
  `notary_profile` would otherwise give an app that isn't notarized. All three systems' options are
  checked on each.
- **What is in `hob.exs` isn't repeated where it may be a password:** a value under an unknown name, and
  whatever stands where the file can't be read. Elixir's messages quote the line, a token or a value, so
  any exception from the file is caught, and the report has its type, the file and the line instead. Two
  things are passed on: the message of a `RuntimeError`, which its author wrote for people to read, and the
  name of a variable that isn't set. What the file prints, throws or exits with is the author's too.
- **All problems are reported at once,** before the build, which takes minutes. The packagers know what
  they need, so each has functions that list it (`problems`, `option_problems`, `tool_problems`), and
  checks again itself.
- **The certificate and the notary login are tried before the build,** by signing a small program and with
  `notarytool history`. A list of certificates wouldn't do: `codesign` takes names that aren't in it.
- **The release is built by a second Elixir with `MIX_ENV=prod`,** the same one that runs the task.
  Switching the environment inside one VM would leave `:dev`'s modules loaded. That a release has no
  hob_dev in it is checked twice: in `mix.exs` before, and in the release after.
- **Clean means two things.** The release goes to a folder that didn't exist. And the app's own part of
  `_build/prod` is deleted first, because Mix copies `priv` where it can't make links, and never takes
  out what was deleted since. The same goes for a path dependency with such a copy. Other dependencies
  stay compiled: a hob app's native library takes long.
- **One run at a time in a project,** with the lock that Mix takes for its own builds,
  `Mix.Sync.Lock`. It holds a loopback socket, so it ends with the process, on all three systems.
  Mix's public function for it waits, and a second run should stop, so the task uses the private module; a
  test fails if that changes. It is in the temporary folder: two shells with a different `TMPDIR` don't see
  each other, and `MIX_OS_CONCURRENCY_LOCK=0` turns it off.
- **An `identity/0` that raises is a line in the report,** with where it raised, as in `mix hob.doctor`. It is
  the app's own code and can raise anything, and the rest of the report is still worth having.
- **The task chooses the folder for the production build itself,** and hands it to that build as
  `MIX_BUILD_PATH`, so what is cleaned is what is built into. It first worked out where Mix would build, and
  with an empty `MIX_BUILD_PATH`, which Mix takes for the project's folder, it cleaned a folder outside the
  project. `MIX_BUILD_ROOT` isn't followed. A link there is refused before anything is deleted.
- **What the licence notices lack is printed with the other warnings.** The macOS and Windows packagers log it
  by default, where it is scattered through the build's output and gone if the app logs errors only. They
  take a function, `:warn`, instead.
- **Everything is made in a hidden folder inside `dist/`** and renamed at the end, so `dist/` never has
  half a result.
- **The icons' age is compared by file time,** as nothing else says what they were made from. The newest
  icon counts, because `git pull` writes only the files that differ, and two seconds are forgiven,
  because git writes them in any order.
- **One option, `--check`.** There is none for the target system, because there is no choice.

## Consequences

- `identity/0` is read from the `:dev` build. An app that calls itself something else in production
  gets packages with the wrong name and id, and nothing notices.
- That an app opens its window without hob_dev, which
  `2026-12-30-hob-dev-is-a-separate-development-package.md` wants seen, is still not checked by anything.
  The output says so.
- An app with several identities can't be packaged with this task.
- Icons that are committed and whose picture is touched later have to be made again, also if the picture
  is the same.
- An app that needs the notary service can't be packaged without a network, and is told so before the
  build.
- A new option in a packager has to be added to `HobDev.Release.Config` too.
- hob's core is being rewritten. Where an app's identity comes from is in one function,
  `identity/1` in the task.
