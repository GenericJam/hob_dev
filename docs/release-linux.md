# Packaging for Linux

`HobDev.Release.Linux.package(app, output_dir, opts)` turns a `HobDev.Release.App` and a finished
`mix release` into two files:

- `my-notes_1.2.0_amd64.deb`, for Debian, Ubuntu and Pop!_OS, installed for everyone;
- `my_notes-1.2.0-linux-x64.tar.gz`, which one person can install without root.

[`mix hob.release`](release.md) calls it. It does step 3 below for you, and says what is missing of the
icons and tools. `max_glibc` and `maintainer` are options in `hob.exs`.

## Before

1. **Build on the oldest system you support.** A program runs only where glibc is at least as new as
   where it was built: a build made on Ubuntu 22.04 (glibc 2.35) runs on 22.04 and later, one made on
   24.04 doesn't run on 22.04. The result's `glibc` is the version the files really need, and
   `max_glibc: "2.35"` fails when one needs more.
2. **Make the icons** with `mix hob.icon --platforms`. `icons_dir` is the folder it writes.
3. **Make the release** with `MIX_ENV=prod mix release`. Delete the old one first: `--overwrite`
   leaves an earlier version's files beside the new ones, and such a release is refused.
4. **Install the tools:** `sudo apt install dpkg-dev binutils desktop-file-utils appstream`. The last
   two check the desktop entry and the metainfo; without them the result has a warning instead.

Every library that a file in the release needs has to be in the release, where that file looks for
it, or in a Debian package. One that is only on the build machine is an error, with its name. A
library that you ship goes beside its user, which is linked with `-Wl,-rpath,'$ORIGIN'`.

### Erlang distribution

The packaged app never starts with a node name, so other programs can't connect to it:

- **Overridden:** `launch` sets `RELEASE_DISTRIBUTION=none`, and clears every `RELEASE_*`, `ERL_*` and
  `ELIXIR_*` variable that it inherits, harmless ones such as `ERL_MAX_PORTS` too. What the app needs
  goes in `rel/env.sh.eex` or `rel/vm.args.eex`, which are read after that.
- **Left out:** `epmd`, the one program of Erlang's that would listen on the network by itself.
- **Refused at each start:** `erts-*/bin/erl` asks `erlexec` for the final arguments, after `env.sh`,
  `vm.args`, the files it includes and `ERL_FLAGS`. With `-name` or `-sname` among them it stops.
- **Refused when packaging:** the same check, by running the packaged copy's `launch` up to where
  Erlang would start. This runs your `env.sh`, in an empty home folder.

The app's own code can still call `Node.start/2`, which works if some program has an `epmd` running.

## What is in them

| `.deb` | Tarball, once installed | |
| --- | --- | --- |
| `/opt/my_notes/` | `~/.local/lib/my_notes/` | the release, with `launch` |
| `/usr/bin/my_notes` | `~/.local/bin/my_notes` | a link to `launch` |
| `/usr/share/applications/<id>.desktop` | `~/.local/share/applications/…` | the menu entry |
| `/usr/share/metainfo/<id>.metainfo.xml` | `~/.local/share/metainfo/…` | for software centres |
| `/usr/share/icons/hicolor/<N>x<N>/apps/<id>.png` | `~/.local/share/icons/…` | the icons |
| `/usr/share/doc/my-notes/copyright` | `~/.local/lib/my_notes/THIRD-PARTY-NOTICES.txt` | the licences of what others made |

- `<id>` is the app's identifier. It is also `StartupWMClass`, so it has to be the id of the app's
  `Hob.Application.Identity`: that is how the dock knows whose window it is.
- The licence texts are those of Erlang, Elixir and the packages in the release. The packages' come from
  the project's `deps`, so call `package/3` from the project, with Mix running. `warnings` names each
  package without a licence file. What the text doesn't cover, your app's own licence among it, is in
  [the decision record](https://github.com/GenericJam/hob_dev/blob/main/decisions/2026-12-30-licence-notices.md).
- The packaged copy leaves out what a run left in the release (`tmp`, `erl_crash.dump`), debugging
  emulators and hob's inspector builds. Libraries and Erlang's own programs are stripped; other
  programs aren't. The release itself isn't changed.
- `Depends` comes from `dpkg-shlibdeps`, which reads what the programs and libraries link to. It
  can't see what they open while running. Vulkan is one of those, so the package recommends its
  loader, `libvulkan1`, and `mesa-vulkan-drivers`.
- A pre-release such as `1.2.0-rc.1` is `1.2.0~rc.1` for Debian, which sorts it before `1.2.0`.
- The `.deb`'s maintainer is the app's publisher. Debian expects `Name <address>`; pass
  `maintainer:` if the publisher has no address.

`launch` sets `RELEASE_TMP` to a private folder in `$XDG_RUNTIME_DIR`, or to `~/.cache/my_notes/tmp`
without one, and crash dumps go to `~/.cache/my_notes/erl_crash.dump`: the installed release can be
read-only. It takes no arguments, because the release's `start` command drops them.

## Installing

```sh
sudo apt install ./my-notes_1.2.0_amd64.deb     # and: sudo apt remove my-notes

tar -xzf my_notes-1.2.0-linux-x64.tar.gz
./my_notes-1.2.0-linux-x64/install.sh           # or install.sh /another/folder
~/.local/lib/my_notes/uninstall.sh
```

`install.sh` over an earlier version replaces it; close the app first. It changes nothing and says
why when it finds:

- anything it didn't put there, at a path it has to use. A link there is never followed;
- a folder with `%`, `=`, `\` or a control character in its name, where the app wouldn't start.

`uninstall.sh` takes no folder, as it knows its own. It removes the files that were installed, and the
folders that `install.sh` had to make if they are empty. Settings, data and logs stay. So does a menu
entry or icon that the person changed: an update leaves it as it is too, and both scripts say so.

Everything is really in the hidden `lib/.<id>/`, and `lib/my_notes` is a link into it. When
`install.sh` fails or is killed, the old version or the new one is there, whole. Running either script
again clears up what the last run left. If `uninstall.sh` is killed in its last moment, it is gone
itself: then a small hidden folder can stay until `install.sh` runs again, or an empty `lib/`.
That folder is the app's. What you add in its `a` or `b` goes with the next update.

Two runs at once take turns, by a lock on `lib/`. It ends with the script, also when that is killed.
Where that can't be had, on some network drives or without `flock`, the scripts say so and go on.

## AppImage and Flatpak

Neither is made. What each would take:

- **AppImage:** the same release, entry and icon in an `AppDir` with an `AppRun` that does what
  `launch` does, packed with `appimagetool`. It still needs the system's glibc and graphics drivers,
  so the oldest-system rule stays. Nothing installs the menu entry, and without it the dock shows
  no icon.
- **Flatpak:** a manifest against a runtime such as `org.freedesktop.Platform`, which brings its own
  glibc, so the release has to be built inside its SDK. The app then runs in a sandbox: it needs
  permission for the display (`--socket=wayland`, `--socket=fallback-x11`, `--device=dri`) and has to
  open files through portals.

## Checked, and not

Checked on Pop!_OS 22.04, x86-64, with a small release that has no window: the `.deb` unpacked with
`dpkg-deb` and started from a read-only folder; the tarball installed, started from its menu entry
with `gio launch`, updated and removed, also in a folder with spaces, quotes and `$` in its name. The
tests kill both scripts before every command that changes something and halfway through copies and
deletions, and make each of those commands fail.

Not checked: installing the `.deb` with `apt`, a window and its dock icon, arm64, `lintian`, and
other distributions. `lintian` is expected to object to `/opt`, which Debian keeps for others.
