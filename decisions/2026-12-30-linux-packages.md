# Linux gets a .deb and a per-user tarball

- Date: 2026-12-30
- Status: accepted

## Context

A hob app has to reach people who have neither Elixir nor Erlang. CaraScan and CaraFile already ship
a `.deb` and a tarball from shell scripts; `HobDev.Release.Linux` is made from those. An installer
that runs as somebody else's user deletes folders, so what it may delete had to be settled.

## Decision

- **Two formats.** The `.deb` for Debian and its relatives, with dependencies from `dpkg-shlibdeps`;
  the tarball for everyone else and for people without root. No AppImage or Flatpak:
  `docs/release-linux.md` says what they would take.
- **One start script, `launch`, inside the release,** with `bin/<app>` a link to it. The scripts
  before this found the release from the link's own place, and failed when `~/.local/bin` was itself a
  link. It also turns distribution off, whatever the release says.
- **`uninstall.sh` takes no folder.** `install.sh` leaves a mark in `lib/<app>`, named after the
  app's identifier, with the folder and the folders it made. Without that mark neither script replaces
  or removes anything. An argument could name the wrong folder, and an empty variable is one.
- **`install.sh` refuses folder names with `%`, `=`, `\` or control characters** instead of quoting
  them. GLib looks for the program before it turns `%%` into `%`, so GNOME shows no entry; the entry
  format has no `=` in a program's path; and the release's script passes its path through `echo`, which
  in `dash` turns `\b` into a backspace.
- **`install.sh` never makes an icon cache,** and refreshes one that exists with `-f`. GTK trusts a
  cache it finds, so making one hides icons that other apps add later.
- **A release that isn't clean is refused,** not cleaned: another version than the app's, files of an
  earlier build, no Erlang, or only GPUI's development library.

## Consequences

- Both packages are made or neither, so packaging needs `dpkg-dev` and so a Debian system. That is
  also where the dependencies can be worked out.
- The packages are only as portable as the build machine's glibc. The result reports what is needed.
- `mix release --overwrite` after a version bump isn't enough; the old release has to go.
