# Changelog

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this
project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- The development server from hob's repository: `mix hob.server` (MCP and dashboard), `hob.smoke`,
  `hob.monkey`, `hob.record` and `hob.gen.flow_test`. Names and behaviour are unchanged; apps now
  depend on this repository for them. What changed before the move is in
  [docs/changelog-before-the-import.md](https://github.com/GenericJam/hob_dev/blob/main/docs/changelog-before-the-import.md).
- `mix hob.server` refuses requests whose `Host` isn't `127.0.0.1`, `localhost` or `[::1]`, checks every
  `Origin` it is sent, and never leaves the token readable by others while it writes `server.json`. The
  file is now replaced instead of written over, so `--file` can't name a device such as `/dev/null`. An
  id for the folder above the default traces no longer passes for a trace.
- The repository: project file, checks (`mix ci`), CI, and the first decision record.
- `HobDev.Release.MacOS`: a macOS app bundle from a finished `mix release`, with signing,
  notarizing, and a disk image or zip. Frameworks in an app's `priv` are signed too. Signing with a
  Developer ID and notarizing haven't been tried yet.
- `HobDev.Release.Windows`: a folder, a zip and an Inno Setup installer from a finished
  `mix release`, with a launcher that shows no console window and keeps one copy of the app running,
  and an MSIX manifest. Not yet run on Windows.
- `HobDev.Host` and `HobDev.Push`: pair two programs with a one-time code, then send changed modules
  into the running VM in one step. Loopback only.
