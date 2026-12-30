# Packaging a hob app for macOS

`HobDev.Release.MacOS` turns a finished `mix release` and a `HobDev.Release.App` into a macOS
`.app` bundle, generates its `Info.plist`, launcher and Hardened Runtime entitlements, signs
every Mach-O binary inside-out, and prepares the commands to notarize, staple and wrap the
bundle in a `.dmg` or `.zip`.

## Status: what was and was not verified

Everything here was built and tested on Linux. Bundle assembly, Mach-O header parsing, plist
XML escaping, shell quoting, signing order, release cleanup and command construction are unit-
and property-tested on Linux. Signing (`codesign`), notarization (`xcrun notarytool`), stapling
(`xcrun stapler`), disk images (`hdiutil`), ZIP packaging (`ditto`), Gatekeeper (`spctl`), and
launching the resulting `.app` from Finder have **not** been run on macOS yet.

## Prerequisites

On macOS:

- A finished production release: `MIX_ENV=prod mix release --overwrite`
- `icon.icns` in `app.icons_dir` (from `mix gpui.icon --platforms`)
- `export RELEASE_DISTRIBUTION=none` in `rel/env.sh.eex` so the desktop app does not start `epmd`
- Xcode Command Line Tools (`xcode-select --install`) for `codesign`, `xcrun notarytool` and
  `xcrun stapler`; `hdiutil`, `ditto` and `spctl` ship with macOS
- A Developer ID Application certificate in your keychain (or `"-"` for local ad-hoc testing)
- An App Store Connect API key or keychain profile for notarization:
  `xcrun notarytool store-credentials "hob-notary" --apple-id ... --team-id ...`

## Bundle layout

`HobDev.Release.MacOS.package/3` writes:

```text
<Name>.app/
  Contents/
    Info.plist
    MacOS/<Name>           POSIX launcher script (chmod 0755)
    Resources/
      icon.icns
      release/             copy of _build/prod/rel/<otp_app> with symlinks preserved
```

`CFBundleIconFile` is `icon` (no extension), matching `Contents/Resources/icon.icns`.

When Finder opens an app, its working directory is `/` and `/Applications` (and App
Translocation paths) are read-only. The launcher sets `RELEASE_DISTRIBUTION=none`, points
`RELEASE_TMP` and `ERL_CRASH_DUMP` at `${TMPDIR:-/tmp}/<identifier>`, creates that directory,
and `exec`s `Contents/Resources/release/bin/<otp_app> start "$@"`.

Before finishing, `clean_release!/1` removes stray logs and crash dumps, development-only
`*inspect*` NIFs, Rustler's duplicate `gpui_nif.so` when a variant `gpui_nif_*.so` exists, and
ERTS debug/instrumented emulator binaries (leaving `.beam` files alone).

## Info.plist options

Pass options to `package/3` or `info_plist/2`:

- `:minimum_system_version` — default `"13.0"`
- `:build_version` — `CFBundleVersion`, defaults to `app.version` (must increase on each upload)
- `:category` — `LSApplicationCategoryType` UTI
- `:copyright` — `NSHumanReadableCopyright`
- `:document_types` — list of maps (`:name`, `:role`, `:content_types`, `:extensions`,
  `:handler_rank`, `:icon_file`) for `CFBundleDocumentTypes`
- `:usage_descriptions` — short atoms (`:camera`, `:microphone`, `:documents_folder`, etc.) or
  exact `"NS...UsageDescription"` strings

## Hardened Runtime entitlements

`entitlements_plist/1` enables the three entitlements the BEAM needs under the Hardened
Runtime (required for notarization):

- `com.apple.security.cs.allow-jit` — lets the BEAM JIT allocate `MAP_JIT` pages.
- `com.apple.security.cs.allow-unsigned-executable-memory` — allows executable memory outside
  `MAP_JIT` if an OTP code path falls back.
- `com.apple.security.cs.disable-library-validation` — allows `dlopen` of bundled NIFs (`.so`)
  and `.dylib` files not signed by Apple or the same Team ID.

Signing applies entitlements only to `beam.smp` and the outer `.app` bundle, not to nested
`.so` or `.dylib` libraries.

## Signing order, notarizing and distribution

`HobDev.Release.MacOS.sign/3` finds Mach-O files by reading headers directly in Elixir
(`HobDev.Release.MachO`, skipping symlinks) and signs inside-out:

1. Mach-O libraries and bundles (`.dylib`, `.so`) — deepest paths first, no entitlements
2. Mach-O executables (helpers, `erlexec`, `beam.smp`) — deepest paths first; BEAM gets
   entitlements
3. Nested bundles (`.framework`, `.xpc`, `.appex`, `.bundle`, `.app`) — deepest first
4. Outer `<Name>.app` bundle — with entitlements

Never pass `--deep` when signing; use `verify_command/1` (`codesign --verify --deep --strict`)
after signing.

To distribute:

- **DMG:** `create_dmg/3` stages the signed `.app` and an `/Applications` symlink and runs
  `hdiutil create`. Submit with `notarize/3`, then run `staple/2` on the `.dmg`.
- **ZIP:** `create_zip/3` uses `ditto -c -k --sequesterRsrc --keepParent` (plain `zip -r` can
  break symlinks and extended attributes). Apple cannot staple `.zip` files: notarize and
  staple the `.app` first or ship a `.dmg`.

## Signing from Linux with `rcodesign`

According to the `apple-codesign` (`rcodesign`) documentation, signing `.app` bundles,
submitting `.zip`/`.dmg` for notarization with an App Store Connect API key, and stapling work
from Linux. Two caveats apply:

- `rcodesign` cannot create `.dmg` files or inspect/sign inside an existing `.dmg` on Linux;
  sign the `.app` before building the `.dmg` on macOS.
- Since `rcodesign` 0.25.0, `--entitlements-xml-file` and `--code-signature-flags` do not
  inherit to nested binaries. Use a TOML config file to scope entitlements to `beam.smp` and
  the outer `.app`.

`HobDev.Release.MacOS` runs Apple's macOS tools; `rcodesign` is not wired in yet.
