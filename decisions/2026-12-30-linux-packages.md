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
  link. It also turns distribution off and drops what the environment sets for Erlang.
- **Distribution is checked by its effect.** `env.sh`, `vm.args`, the files that includes and five
  variables can all name a node, and two reviews each found a spelling that a search had missed. So
  `erl` in the package asks `erlexec -emu_args_exit` what it would start, and stops at a name.
  Packaging runs the copy as far as that.
- **`uninstall.sh` takes no folder.** An argument could name the wrong one, and an empty variable is
  one. It is installed with the app and finds the rest from its own place.
- **All that `install.sh` owns is in `lib/.<identifier>/`:** the release in `a` or `b`, and a record of
  the folders it had to make. All but `lib/` and those above it, where the record itself goes, are
  written down before they are made. `lib/<app>` is a link to `a` or `b`, so an
  update switches in one step. A first version deleted the old folder in place; stopped there, it
  left a half that neither script recognised.
- **A file in `share/` is ours if it is what we wrote,** which a copy inside the release tells.
  Anything else there is the person's, also an entry of ours that they edited: it is never replaced or
  removed. A list of names wouldn't tell the two apart.
- **One function, `ours`, decides what the scripts may write to or remove** outside
  `lib/.<identifier>/`, and whether that folder is theirs. It goes by what is at the path itself: the text of a link, the
  first line of the record, the content of a file. Only for a file that was being put when a run was
  stopped, and so can be half written, does it go by the path, which was noted before. Links aren't
  followed. Everything is checked before the first change.
- **The lock is `flock` on `lib/`** rather than a file or folder: it can't be left behind by a crash.
- **A library that only the build machine has is an error,** not a warning: the app wouldn't start.
  The packager looks each one up itself, from `readelf` and `dpkg-query`, because `dpkg-shlibdeps`
  only mentions some of them, in text that isn't meant to be read by programs.
- **`install.sh` refuses folder names with `%`, `=`, `\` or control characters** instead of quoting
  them. GLib looks for the program before it turns `%%` into `%`, so GNOME shows no entry; the entry
  format has no `=` in a program's path; and the release's script passes its path through `echo`, which
  in `dash` turns `\b` into a backspace.
- **`install.sh` never makes an icon cache,** and refreshes one that exists with `-f`. GTK trusts a
  cache it finds, so making one hides icons that other apps add later.
- **A release that isn't clean is refused,** not cleaned: another version than the app's, files of an
  earlier build, no Erlang, or only hob's development library.

## Consequences

- Both packages are made or neither, so packaging needs `dpkg-dev` and so a Debian system. That is
  also where the dependencies can be worked out.
- The packages are only as portable as the build machine's glibc. The result reports what is needed.
- `mix release --overwrite` after a version bump isn't enough; the old release has to go.
