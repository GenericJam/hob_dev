# Packaging for macOS

`HobDev.Release.MacOS` turns a finished `mix release` into an app bundle, signs it, wraps it in a
disk image or zip, and has Apple notarize it.

**Checked on a Mac** (Apple silicon, macOS 27.2.1, 30 December 2026), with a one-window hob app and an
ad-hoc signature: packaging, signing, the `.dmg` and the `.zip`; starting it with `open`; opening a
document with it.

**Not checked:** a Developer ID signature, notarizing and stapling, another Mac, an Intel Mac, and
the camera and microphone prompts.

## Making one

[`mix hob.release`](release.md) does all of this, with the options from `hob.exs`: it builds the release,
signs it, and makes the disk image. With a certificate and a notary profile it also notarizes and staples.
It has run on a Mac without a certificate: the app from its disk image starts and answers clicks, tried
with `HOB_HEADLESS=1`, so with its window off the screen.
What follows is what it calls.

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
- `mix release` replaces the symlinks in an app's `priv` with copies, and `codesign` then refuses a
  framework. `package/3` puts back the ones every framework has (`Versions/Current`, and those beside
  `Versions`), where the copies are the same as what they stand for. Others stay copies.
- A release has every native library of hob that was ever built or downloaded for the app, also the
  inspector's, at up to 36 MB each. The bundle gets only the one the release loads. If the release
  can't say which that is (`hob_native` before 0.1.0-rc.1), it gets all of them.

## In the bundle

```text
My Notes.app/Contents/
  Info.plist
  MacOS/My Notes            shell script that starts the release
  MacOS/beam.smp            Erlang's emulator, with epmd, erl_child_setup and inet_gethost
  Resources/icon.icns
  Resources/THIRD-PARTY-NOTICES.txt
  Resources/release/        a copy of the release, less its tmp/, what `unshipped/1` lists and spare libraries
```

The emulator is in `Contents/MacOS` because macOS decides which app a process belongs to by the path
of the program it runs. `package/3` changes one line of the release's `erl` script to start it there.
The release has to have its own Erlang, which is what `mix release` does unless `include_erts` is off.

`THIRD-PARTY-NOTICES.txt` has the licences of Erlang, Elixir and the packages in the release. The
packages' come from the project's `deps`, so call `package/3` from the project, with Mix running. It logs
a warning for each package without a licence file, or calls the function you give as `warn:` with it;
`mix hob.release` prints them with the others. `HobDev.Release.Notices.collect/1` returns the same
warnings. What the text doesn't cover, your app's own licence among it, is in
[the decision record](https://github.com/GenericJam/hob_dev/blob/main/decisions/2026-12-30-licence-notices.md).

The script turns Erlang distribution off, so no `epmd` starts, unless the release's `env.sh` turns
it on. It keeps the release's temporary files and a crash dump in
`$TMPDIR/<identifier>-<user id>`: an installed app can't write beside itself. The app starts in `/`.

## The launcher is a script

Apple's developer support
[advises against](https://developer.apple.com/forums/thread/761342) an app whose main program is a
script, and says that the privacy settings
[expect a native one](https://developer.apple.com/forums/thread/678819). What we know:

- **Rosetta.** macOS runs script-only apps translated on Apple silicon
  ([Apple](https://developer.apple.com/documentation/apple-silicon/building-a-universal-macos-binary)).
  `package/3` reads the emulator's processors and writes `LSArchitecturePriority`, as Apple says.
  On a Mac with Rosetta the app ran as arm64.
- **One process.** Every step is an `exec`, so the BEAM keeps the process macOS started.
- **The app has its name.** The menu bar shows it, and `NSBundle.mainBundle` has the app's
  identifier. Lists of processes say `beam.smp`.
- **Documents.** Opening one starts the app, and opening another starts no second copy. hob has no
  way yet to tell the app which document it was.
- **Not known:** which program a camera or microphone prompt names.

The [decision record](https://github.com/GenericJam/hob_dev/blob/main/decisions/2026-12-30-the-emulator-runs-from-contents-macos.md) has what was
tried.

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
