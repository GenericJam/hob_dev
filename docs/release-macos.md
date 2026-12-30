# Packaging for macOS

`HobDev.Release.MacOS` turns a finished `mix release` into an app bundle, signs it, wraps it in a
disk image or zip, and has Apple notarize it.

**None of this has run on a Mac.** On Linux, a small real release was packaged and its launcher
started it; its programs were Linux ones. The signing order was checked on programs from a macOS
build of Erlang, with a script standing in for `codesign`. `codesign`, `notarytool`, `stapler`,
`hdiutil` and `ditto` have never been run from here, and no bundle has been opened from Finder.

## Making one

Build the release on a Mac, for the processor it is for: a release carries its own Erlang.

```elixir
alias HobDev.Release.{App, MacOS}

app = %App{name: "My Notes", otp_app: "my_notes", version: "1.0.0",
           identifier: "com.example.my-notes", publisher: "Example",
           release_dir: "_build/prod/rel/my_notes", icons_dir: "priv/branding/generated"}

{:ok, bundle} = MacOS.package(app, "dist", document_types: [%{name: "Note", extensions: ["note"]}])

identity = "Developer ID Application: Example (TEAMID)"
{:ok, _signed} = MacOS.sign(app, bundle, identity)
{:ok, dmg} = MacOS.create_dmg(app, bundle, "dist/My Notes.dmg", identity)
{:ok, _id} = MacOS.notarize(dmg, {:keychain_profile, "notary"})
:ok = MacOS.staple(dmg)
```

- What goes wrong comes back as `{:error, sentence}`, to be shown to the person as it is.
- With `"-"` as the identity the app is signed for this Mac only and can't be notarized.
- Store the notary login once: `xcrun notarytool store-credentials notary`. It asks for the
  password. There is no way to give a password here, because it would show in the process list.
- For a zip: `create_zip/2`, `notarize/2` on the zip, `staple/1` on the *app*, and `create_zip/2`
  again. A zip can't hold Apple's ticket.
- Apple allows digits and dots in versions. `1.0.0-rc.1` becomes `1.0.0`; pass `build_version:` to
  tell the two apart.
- `package/3` refuses symlinks that leave the bundle or lead nowhere, because `codesign` does. It
  replaces an earlier bundle only once the new one is complete.
- Every GPUI library in the release is shipped, also the inspector's, at about 50 MB each: their
  names don't show which one the release loads. Delete the others from `gpui_native`'s
  `priv/native` before `mix release`.

## In the bundle

```text
My Notes.app/Contents/
  Info.plist
  MacOS/My Notes            shell script that starts the release
  Resources/icon.icns
  Resources/release/        a copy of the release, less its tmp/ and what `unshipped/1` lists
```

The script turns Erlang distribution off, so no `epmd` starts, unless the release's `env.sh` turns
it on. It keeps the release's temporary files and a crash dump in
`$TMPDIR/<identifier>-<user id>`: an installed app can't write beside itself. The app starts in `/`.

## The launcher is a script

This is the weakest part. Apple's developer support
[advises against](https://developer.apple.com/forums/thread/761342) an app whose main program is a
script, and says that the privacy settings
[expect a native one](https://developer.apple.com/forums/thread/678819). What we know:

- **Rosetta.** macOS runs script-only apps translated on Apple silicon
  ([Apple](https://developer.apple.com/documentation/apple-silicon/building-a-universal-macos-binary)).
  `package/3` reads the emulator's processors and writes `LSArchitecturePriority`, as Apple says.
- **One process.** Every step is an `exec`, so the BEAM keeps the process macOS started. Seen on
  Linux.
- **The BEAM doesn't know its app.** Apple's published CoreFoundation finds an app's `Info.plist`
  from the running program's path, and only if that is in `Contents/MacOS`. The emulator is in the
  release. So `NSBundle.mainBundle` should have no identifier, and what depends on it, such as
  notifications and URL schemes, should fail. This follows from the source; it wasn't seen.
- **Not known:** whether the Dock and menu bar show the app's name, whether a document opened in
  Finder reaches the app, and which program a camera or microphone prompt names.

A small native launcher that `exec`s the release would settle Rosetta, but not the third point: the
emulator itself would have to run from `Contents/MacOS`. Settle this on a Mac before shipping.

## Signing

Every Mach-O file is signed, found by its header and not its name. Contents come before what holds
them, and the app last. Then `codesign` verifies each of them, because checking the app doesn't check
the signatures of programs in `Contents/Resources`.

Apple accepts only programs with the *hardened runtime*, which forbids things the BEAM does.
`beam.smp` gets these exceptions, and so does the app:

| Entitlement (`com.apple.security.cs.`) | Why |
| --- | --- |
| `allow-jit` | The JIT's memory on Apple silicon, and its second choice on Intel |
| `allow-unsigned-executable-memory` | On Intel the JIT first maps memory twice, which `allow-jit` doesn't cover |
| `disable-library-validation` | NIFs, and libraries they need, that your team didn't sign; every NIF, with an ad-hoc signature |

The fourth argument of `sign/4` changes them. The camera and microphone need
`com.apple.security.device.camera` and `com.apple.security.device.audio-input` as well as a usage
description. Other programs in the release get the hardened runtime without exceptions, so one with a
JIT of its own may not run.

**Libraries from outside.** Erlang's `crypto` often links to Homebrew's OpenSSL by its full path, and
then fails on other Macs. Before shipping, look for libraries that aren't macOS's own or found
relative to the app:

```sh
find "dist/My Notes.app" -type f -exec sh -c \
  'file -b "$1" | grep -q Mach-O && otool -L "$1"' _ {} \; |
  awk '/^[^\t]/ {file = $0} /^\t/ && $1 !~ "^(/usr/lib/|/System/|@)" {print file, $1}'
```

It should print nothing. A `.dylib` also lists itself first, by the path it was built for; that line
does no harm.

## From Linux

[`rcodesign`](https://github.com/indygreg/apple-platform-rs) is a separate tool that signs and
notarizes without a Mac. It isn't used or tested here.
