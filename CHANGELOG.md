# Changelog

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this
project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed

- With `sign` under `windows` in `hob.exs`, `mix hob.release` signs everything in a Windows package that isn't
  signed yet: Erlang's programs and every library too, and the uninstaller. Smart App Control in Windows 11
  can block an app for one unsigned library. A command can take several files at once, as `"{files}"`.
  [Signing](https://github.com/GenericJam/hob_dev/blob/main/docs/release-windows.md#signing) has the one for
  Azure Artifact Signing. (#38)

### Fixed

- A secret of `mix hob.smoke` is masked in the app's output also if it ends in a line end or has colour codes in it.
  One from a file often ends in a line end. (#34)
- An app that can't be started because a value of its environment isn't UTF-8 no longer has the start of that value
  in the error, and the error says what is wrong. (#34)

## [0.1.0-rc.2] - 2027-01-01

It needs hob 0.1.0-rc.2.

### Added

- `mix hob.host`, `mix hob.pair` and `mix hob.push`: start the app on another machine, pair the two with three
  words, and send what you changed into the running app, which keeps its state. Tried on one Linux machine
  only. The page is
  [docs/push.md](https://github.com/GenericJam/hob_dev/blob/main/docs/push.md). The app goes on there when its
  last window is closed, and the next change opens it again; this needs the hob after 0.1.0-rc.2 and an
  app of `Hob.Windows`.
- `mix hob.server --token-file PATH` reads the token from a file. Prefer it, or `HOB_DEV_TOKEN`, to
  `--token`, which every user of the machine can read in the list of processes. (#28)

### Changed

- `HobDev.Host` lets a push replace modules of the app's own build, if it is given that as `:build`. That option
  takes the place of `:native`, and `HobDev.Push.connect/3` takes a `HobDev.Push.Build` instead of the
  native library. `HobDev.Push.pair/4` also returns the target's system. Both machines need this version:
  0.1.0-rc.1 speaks another protocol, and is told so.
- `mix hob.release` and its `--check` refuse the id of a new project, which begins with `com.example.` or
  `com.example-`: it can't be changed after the first release. They warn of a new project's icon and of a
  missing `description` in `mix.exs`. (#32)

### Fixed

- Packages for macOS and Windows no longer carry hob's development library beside the one the app
  loads: 35 MB less in an app on macOS that was run with `mix run` before. (#26)
- `mix hob.server` and the tasks that start an app: on a busy machine, a program that ended at once could crash
  the launcher instead of being reported.
- On macOS and Linux, launched apps end with `mix hob.server`, `mix hob.smoke`, `mix hob.monkey` and
  `mix hob.record`, also when these are killed: SIGTERM, then SIGKILL after 5 seconds. On Windows they still
  keep running if the server is killed. (#28)
- Launched apps no longer inherit `HOB_DEV_TOKEN` and `HOB_DEV_SERVER_FILE`. (#28)
- A line of output that never ends no longer takes more and more memory: one of over 16 KB counts as
  several. Output that isn't UTF-8 no longer makes the `output` tool and `mix hob.smoke` fail. (#28)
- The JUnit report of `mix hob.smoke` is valid XML whatever bytes an error has. What isn't UTF-8 is a `?`
  there, and characters XML can't hold are left out. (#29)
- `mix hob.smoke` masks the values of `--secret` in the application's last output, which it prints when
  the application stops during a flow or doesn't start. (#30)
- `mix hob.smoke` said that a flow passed whose application had logged an error, if the application has
  hob 0.1.0-rc.1 and a secret is also a word of its report, such as `failure`. With the secret `warning`,
  a logged warning now fails the flow there. (#30)
- `mix hob.smoke` refuses a `--secret` without a value. (#30)
- On Windows an app started without `headless` is on the screen. It ran with a window that nobody could see,
  so `mix hob.record` had nothing to click in. (GenericJam/hob#28)
- On Windows `mix hob.release` says that `_build` isn't a folder when it is a file. It said only that mix
  release failed.
- On Windows `mix hob.release` no longer fails because a package has a link that leads nowhere. Where a
  licence would be, the licence notices name it as left out.

## [0.1.0-rc.1] - 2026-12-31

The first version on Hex. It needs hob 0.1.0-rc.1.

### Added

- The development server from hob's repository: `mix hob.server` (MCP and dashboard), `hob.smoke`,
  `hob.monkey`, `hob.record` and `hob.gen.flow_test`. Names and behaviour are unchanged; apps now
  depend on this repository for them. What changed before the move is in
  [docs/changelog-before-the-import.md](https://github.com/GenericJam/hob_dev/blob/main/docs/changelog-before-the-import.md).
- `mix hob.server` answers only requests whose `Host`, and `Origin` if there is one, is `127.0.0.1`,
  `localhost` or `[::1]`, on every path. `server.json` is replaced in one step instead of written over,
  and on Linux and macOS nobody else can read the token while that happens. A file in a trace
  folder that is a link, or reached through one, isn't served as a file. The page made from
  `trace.jsonl` and `coverage.json` still follows links: the folder is the user's own.
- The repository: project file, checks (`mix ci`), CI, and the first decision record.
- `HobDev.Release.MacOS`: a macOS app bundle from a finished `mix release`, with signing,
  notarizing, and a disk image or zip. Frameworks in an app's `priv` are signed too. Signing with a
  Developer ID and notarizing haven't been tried yet.
- `HobDev.Release.Windows`: a folder, a zip and an Inno Setup installer from a finished
  `mix release`, with a launcher that shows no console window and keeps one copy of the app running,
  and an MSIX manifest. Not yet run on Windows.
- `HobDev.Host` and `HobDev.Push`: pair two machines with three words, then send changed modules into the
  running VM in one step. The host listens on loopback, or on a private address if it is asked to at
  that start. Tried on one Linux machine only.
- `mix hob.release`: checks that all that a package needs is there, builds the production release without
  hob_dev, and makes the packages for the system it runs on, with their SHA-256. `--check` only checks.
  The publisher and the packagers' options are in the new `hob.exs`. Run on Linux only so far.
- `HobDev.Release.Linux`: a `.deb` and a per-user tarball with `install.sh` and `uninstall.sh` from a
  finished `mix release`, with the menu entry, icons, AppStream metainfo, dependencies from the shipped
  libraries and the oldest glibc they run with. Not yet tried with a hob window or with `apt`.
- `HobDev.Release.Notices`: packaged apps carry the licence texts of Erlang/OTP, Elixir, the packages in
  the release and hob's native library, in one file. A package without a licence file is named in a
  warning.

### Fixed

- Packages for macOS and Windows no longer carry a second copy of hob's native library, 16 to 29 MB.
  The packagers looked for it under the name it had before the rename.
- `HobDev.Host` on macOS refused a trusted machine while a few other callers waited. 128 can wait
  now, instead of 5.

[Unreleased]: https://github.com/GenericJam/hob_dev/compare/v0.1.0-rc.2...HEAD
[0.1.0-rc.2]: https://github.com/GenericJam/hob_dev/compare/v0.1.0-rc.1...v0.1.0-rc.2
[0.1.0-rc.1]: https://github.com/GenericJam/hob_dev/releases/tag/v0.1.0-rc.1
