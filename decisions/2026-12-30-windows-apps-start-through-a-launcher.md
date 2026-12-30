# Windows apps start through a small launcher

- Date: 2026-12-30
- Status: accepted

## Context

What `mix release` makes for Windows is started by a batch file. Opened from the Start menu it shows a
console window for as long as the app runs, starts the app a second time when it is already running, and
says nothing useful when it fails. In an MSIX package it doesn't start at all: the `cmd.exe` that reads
the batch file leaves the package, and outside it may not run the package's programs.

CaraScan and CaraFile, two apps that ship on Windows, solved the console window and MSIX with a small
Rust program. It started the release and exited, so it could neither tell whether the app was running nor
report an app that failed to start.

## Decision

- `priv/windows_launcher` is that program for any app. It reads the app's name, release and identifier from
  `launcher.cfg` beside it. Only its icon and version are fixed when it is built.
- It stays as long as the app runs. It holds a named mutex, by which a second launch knows to bring the
  first one's window forward, and it sees the exit code of an app that doesn't start. The mutex is the
  app's and not the folder's, so an installed copy and one from a zip count as the same app.
- The installer doesn't name that mutex as its `AppMutex`. Inno Setup would then refuse to update a running
  app before the installer's own script gets a chance to close it.
- The running program is named after the release (`my_notes.exe`), not after the app (`My Notes.exe`).
  A batch file starts it, and `cmd.exe` reads batch files in the system's code page, which may not have the
  letters of the app's name. Windows shows people the name from the program's version strings.
- An installed app is recognised by a GUID made from its identifier. How it is made never changes, and a
  test holds one value.

## Consequences

- Building a Windows package needs Rust. An app that has native code of its own needs it anyway.
- Task Manager shows the launcher and a `cmd.exe` beside the app.
- If the launcher is ended in Task Manager, the app runs on without the mutex, and opening it again starts
  a second copy.
- On 2026-12-30 none of this had run on Windows. `docs/release-windows.md` says what has.
