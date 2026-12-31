# Apps end with the VM that launched them

- Date: 2026-12-31
- Status: accepted

## Context

An app that `mix hob.server` or a task launched kept running when that VM was killed, and a headless
one can't be seen. `mix hob.record` had a wrapper against that, which sent only SIGTERM. The fork's
wrapper (`feat/inspector-mcp` of GenericJam/gpui) stays as the app's parent and sends SIGKILL too. With a
parent in between, the launcher no longer knows the app's pid, by which it finds the crash reports and
traces of an app that died before its endpoint opened.

## Decision

- **Every launched app is tied to the VM on macOS and Linux**, in one place:
  `Hob.DevServer.Launcher.Tie`. A shell in the background waits until the app's standard input closes,
  as it does with the VM, then sends SIGTERM, and SIGKILL after 5 seconds.
- **The app takes the place of the shell that starts it.** Pid and exit status are its own. The waiting
  shell reads the same standard input, so it would take what is meant for the app. The launcher writes
  nothing there.
- **The signals go to the process group**, though `Signal` never signals one: `xvfb-run mix run` and
  other scripts don't pass a signal on. The reason against it, that the group's id may be somebody else's
  by then, doesn't hold for a shell that is in the group itself. It writes the group as 0 and not as a
  negative number, which one `kill` read as every process of the user.
- **An app that ended by itself leaves its group alone.** A script may have started the app in the
  background.

## Consequences

- An app that leaves its process group, or was started in the background by a script that has ended,
  still outlives a killed VM.
- If the app ends by itself in the moment the VM goes, what it left in its own group can get the
  signals too: an ended process that nobody has collected still counts as there.
- **Windows has nothing like it yet**: apps outlive a killed VM there. A job object would do it, which
  needs a program of our own to start the app.
- When the launcher itself is stopped, apps on macOS and Linux get SIGTERM and 5 seconds, where they
  were killed at once before.
