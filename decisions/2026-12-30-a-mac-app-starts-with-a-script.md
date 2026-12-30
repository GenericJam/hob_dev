# A Mac app starts with a shell script, until a Mac says otherwise

- Date: 2026-12-30
- Status: superseded by 2026-12-30-the-emulator-runs-from-contents-macos.md

## Context

A Mac app's `Info.plist` names the program macOS starts. For a hob app something has to start the
release's own scripts, which end in `beam.smp`.

Apple's developer support advises against a script there
([761342](https://developer.apple.com/forums/thread/761342)) and says that privacy settings expect
a native program ([678819](https://developer.apple.com/forums/thread/678819)). CaraScan's bundle
used a script; no record says how it behaved.

A native launcher that `exec`s the release looks like the answer and is only part of one. According
to CoreFoundation's published source, a process finds its app from the path of the program it runs,
and only if that is in `Contents/MacOS`. After the `exec` that program is `beam.smp`, in
`Contents/Resources/release`, whatever started it.

## Decision

`HobDev.Release.MacOS` writes a `/bin/sh` launcher. No native launcher is built before a Mac has
shown what is wrong with the script, because the likely fault needs the emulator moved, not the
launcher replaced.

`package/3` writes `LSArchitecturePriority`, which Apple gives as the way to keep a script-only app
from running under Rosetta.

## Consequences

- Opening documents from Finder, the app's name in the menu bar, privacy prompts, notifications and
  URL schemes are unproven. `docs/release-macos.md` says so.
- If `NSBundle.mainBundle` turns out to be wrong, the emulator has to run from `Contents/MacOS`, and
  the release's `erl` script, which sets `BINDIR`, has to point there.
