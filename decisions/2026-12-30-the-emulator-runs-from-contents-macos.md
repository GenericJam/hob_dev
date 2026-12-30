# A Mac app's emulator runs from Contents/MacOS

- Date: 2026-12-30
- Status: accepted
- Supersedes: 2026-12-30-a-mac-app-starts-with-a-script.md

## Context

The earlier record kept a shell script as the app's main program until a Mac had shown what was wrong
with it. A one-window hob app, packaged and signed ad hoc, ran on macOS 27.2.1 on Apple silicon.

The script itself is fine. The app opened its window, ran as arm64 in one process, had its own name
in the menu bar and its identifier in LaunchServices, and opening a document twice started one copy.

What was wrong is what the record predicted. With the emulator in `Contents/Resources/release`,
`NSBundle.mainBundle` had no identifier. Three ways round it were tried:

- **`CFProcessPath` in the environment** gives the identifier, but only without the hardened runtime,
  which macOS makes ignore it. Notarizing needs the hardened runtime.
- **The emulator in `Contents/MacOS` with a symlink to it in the release** doesn't work. macOS goes by
  the path the program was started with, which is the symlink's.
- **The emulator in `Contents/MacOS`, started from there,** works.

## Decision

The launcher stays a script. `package/3` moves the emulator to `Contents/MacOS`, with the three
programs Erlang looks for in the same folder and nowhere else: `epmd`, `erl_child_setup` and
`inet_gethost`. It changes the line in the release's `erl` script that starts `erlexec`: `BINDIR`
becomes `Contents/MacOS`, and the folder it was goes to the front of `PATH`, where Erlang finds the
rest, such as `heart`.

The three were found by searching OTP 29.1.2's programs and modules for `BINDIR` and `bindir`, and by
running each in a packaged app. A missing one shows only when it is needed: without `inet_gethost`
the app starts, and the first name lookup ends it.

The other programs stay in the release. Fewer names in `Contents/MacOS` can then clash with an app's
own: an app may well be called Heart, like Erlang's `heart`. `package/3` refuses an app named like one
of those it moves.

It also refuses a release without exactly one Erlang in it, and one where it doesn't find that line,
because the app would otherwise start and only later turn out not to know its identifier.

## Consequences

- A new Elixir that writes `erl` differently needs a change here, and so does a new Erlang that looks
  for another program beside the emulator.
- Processes are still listed as `beam.smp`. Changing that means renaming the emulator, which
  `erlexec` looks for by name.
- Notifications, URL schemes and privacy prompts, which depend on the identifier, are still untried.
