# Releasing a hob app on Linux

`HobDev.Release.Linux` takes a `HobDev.Release.App` and a finished `mix release` and builds
two Linux artifacts:

- A **`.deb`** package (`<pkg>_<version>_<arch>.deb`) for Debian, Ubuntu and Pop!_OS:
  installs to `/opt/<otp_app>/`, `/usr/bin/<otp_app>`,
  `/usr/share/applications/<id>.desktop`, `/usr/share/metainfo/<id>.metainfo.xml`, and
  `/usr/share/icons/hicolor/<N>x<N>/apps/<id>.png`.
- A **per-user tarball** (`<otp_app>-<version>-linux-<arch>.tar.gz`) with `install.sh` and
  `uninstall.sh` for installing without root (default prefix `~/.local`).

## Prerequisites

1. **Disable Erlang distribution.** Add `rel/env.sh.eex` with:

   ```sh
   #!/bin/sh
   export RELEASE_DISTRIBUTION=none
   ```

   A desktop app should not start `epmd`, claim a node name, or expose a distribution cookie
   that lets another local program control it. `HobDev.Release.Linux.package/2` refuses a
   release whose `releases/*/env.sh` does not set `RELEASE_DISTRIBUTION=none`.

2. **Generate hicolor icons.** Run `mix gpui.icon --platforms` (or provide
   `hicolor/<N>x<N>/apps/<identifier>.png` under `app.icons_dir`).

3. **Build the release on Linux:** `MIX_ENV=prod mix release --overwrite`.

4. **System tools:**

   | Tool | Package (`sudo apt install ...`) | Role |
   | --- | --- | --- |
   | `dpkg-deb`, `dpkg` | `dpkg` | Build `.deb` and detect arch (required for `.deb`) |
   | `dpkg-shlibdeps` | `dpkg-dev` | Compute `Depends:` from shipped ELFs (required for `.deb`) |
   | `tar` | `tar` | Build `.tar.gz` (required for tarball) |
   | `readelf`, `strip` | `binutils` | Check minimum glibc and strip symbols (optional) |
   | `desktop-file-validate` | `desktop-file-utils` | Validate `.desktop` entry (optional) |
   | `appstreamcli` | `appstream` | Validate `.metainfo.xml` (optional) |
   | `lintian` | `lintian` | Check built `.deb` for policy issues (optional) |

   Missing optional tools are skipped with a warning naming the tool and apt package.

## What `package/2` does

- Copies the release into a temporary staging directory (your `release_dir` is untouched).
- Removes stray run logs/crash dumps (`release.out.log`, `release.err.log`,
  `erl_crash.dump`), ERTS debug/instrumented emulators, `gpui_native`/`hob_native`
  inspector builds, and Rustler's duplicate plain `*_nif.so` when a variant library exists.
- Runs `strip --strip-unneeded` on `.so` files and `erts-*/bin/*` ELF binaries.
- Reads `.gnu.version_r` (`Version needs`) from every ELF binary to report the highest
  required `GLIBC_*` version and which files demand it. Pass `max_glibc: "2.35"` to fail if
  a binary needs a newer glibc.
- Writes the `.desktop` entry with `StartupWMClass=<identifier>` (matching the X11
  `WM_CLASS` and Wayland `app_id` that GPUI assigns) and proper Desktop Entry escaping.
- Writes AppStream metainfo XML (`<identifier>.metainfo.xml`) linking back to the desktop
  entry.
- Writes launchers that set `RELEASE_TMP="${XDG_RUNTIME_DIR:-/tmp}/<otp_app>-$(id -u)"`
  (mode `700`) so the app has a writable temp directory even when `/opt/<otp_app>` is
  read-only.
- Computes `.deb` `Depends:` with `dpkg-shlibdeps -O --ignore-missing-info`, passing `-l`
  for every directory inside the release containing bundled `.so` files (such as
  `priv/helper/libpdfium.so`).
- Builds the `.deb` with `dpkg-deb --root-owner-group --build` (no `fakeroot` needed) and
  recommends `mesa-vulkan-drivers` by default (override with `recommends: []`).
- Builds the tarball with `install.sh` and `uninstall.sh`. `install.sh` rewrites `Exec=`
  in POSIX `sh` + `awk` (no `sed` delimiter bugs) with two-layer Desktop Entry quoting,
  copies `uninstall.sh` into `$prefix/lib/<otp_app>/`, and refreshes desktop/icon caches
  when those tools exist.
- Defaults AppStream `<release date>` to today's UTC date (`appstreamcli` rejects a missing
  `date` attribute on Ubuntu 22.04) and normalizes directory modes to `0755`.

## Choosing the build machine (glibc)

A Linux binary only runs on systems with the same or newer glibc (`ldd --version | head -1`).
Build on the oldest LTS you want to support (for example, Ubuntu 22.04 for glibc 2.35, which
runs on Ubuntu/Pop!_OS 22.04 and 24.04+). A build made on Ubuntu 24.04 (glibc 2.39) will not
run on 22.04.

## Installing and uninstalling

- **`.deb`:** `sudo apt install ./my-app_0.1.0_amd64.deb` (pulls in `Depends:` and
  `Recommends:`). Remove with `sudo apt remove my-app`.
- **Tarball:** unpack, run `./<stem>/install.sh` (or `./<stem>/install.sh /custom/prefix`).
  Uninstall with `./<stem>/uninstall.sh [prefix]` or
  `<prefix>/lib/<otp_app>/uninstall.sh [prefix]`.

## AppImage and Flatpak (not built)

- **AppImage** would package an `AppDir/` containing the release, launcher, `.desktop`,
  metainfo and icons plus an `AppRun` script, then compress it with `appimagetool`. It still
  shares the host's glibc (and Vulkan/Mesa drivers), so you must still build on your oldest
  supported glibc, and users on Ubuntu 22.04+ may need `libfuse2`.
- **Flatpak** would require a manifest targeting a runtime (e.g. `org.freedesktop.Platform`),
  building or bundling the BEAM release and native libs inside `flatpak-builder`, and
  declaring permissions (`--socket=wayland`, `--socket=fallback-x11`, `--device=dri`,
  portal access for file dialogs/open-uri/notifications). Runtime dependencies and glibc come
  from the Flatpak runtime, at the cost of sandbox integration and portal testing.

## What was and wasn't tested

- Tested on Ubuntu 22.04 (`amd64`, glibc 2.35) with a plain Elixir release (no GPUI NIF):
  building both `.deb` and `.tar.gz`, validating `.desktop` (`desktop-file-validate`) and
  metainfo (`appstreamcli validate --no-net`), unpacking the `.deb` with `dpkg-deb`,
  installing the tarball into scratch prefixes (including spaces, `\`, `` ` ``, `"`, `&`,
  `%`, `$` and `|`), running the launcher, and uninstalling it.
- **Not tested:** `lintian` (not installed on the build host), `sudo apt install` of the
  `.deb` on a clean system, launching a real GPUI app window under X11 or Wayland (dock
  icon and `StartupWMClass` matching), `arm64` builds, or AppImage/Flatpak.
