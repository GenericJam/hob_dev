# Changelog

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this
project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- The repository: project file, checks (`mix ci`), CI, and the first decision record.
- `HobDev.Release.MacOS`: a macOS app bundle from a finished `mix release`, with signing,
  notarizing, and a disk image or zip. Frameworks in an app's `priv` are signed too. Signing with a
  Developer ID and notarizing haven't been tried yet.
- `HobDev.Release.Windows`: a folder, a zip and an Inno Setup installer from a finished
  `mix release`, with a launcher that shows no console window and keeps one copy of the app running,
  and an MSIX manifest. Not yet run on Windows.
- `HobDev.Host` and `HobDev.Push`: pair two programs with a one-time code, then send changed modules
  into the running VM, all or none. Loopback only.
