# Making packages people can install

`mix hob.release`, run in an app's project, makes the packages for the system it runs on:

| On | You get, in `dist/` | More |
| --- | --- | --- |
| Linux | a `.deb`, and a tarball that installs without root | [release-linux.md](release-linux.md) |
| macOS | a `.dmg` | [release-macos.md](release-macos.md) |
| Windows | an installer and a zip | [release-windows.md](release-windows.md) |

**Tried on Linux and on macOS**, each with a small app that has a window. On macOS with the window off
the screen, and without a Developer ID, so neither signed for other Macs nor notarized. The Windows
part has run in tests on Linux only, with scripts in place of that system's tools.

It can't package for another system: a release carries the Erlang and the native libraries of the one
it was built on. Run it on each.

## Before the first time

1. **Depend on hob_dev for development only:** `only: :dev, runtime: false`. Packages have nothing of
   it in them.
2. **Say what the app is called**, in the module that uses `Hob.Application`. Never change the id once
   people have the app.

   ```elixir
   def identity, do: Hob.Application.Identity.new!(id: "org.example.my-notes", name: "My Notes")
   ```

   An id that begins with `com.example.`, as a new project's does, or with `com.example-` is a
   placeholder, and refused.

3. **Make the icons:** `mix hob.icon --source picture.png --platforms`. On Linux they are named after the
   id, so make them again when it changes.
4. **Write `hob.exs`** beside `mix.exs`. Only the publisher is required.
5. **Run `mix hob.release --check`.** It compiles the app in `:dev` to read its identity, reports all
   that is missing at once, with how to get it, and builds no release. The dependencies have to be
   fetched and compile. Of those it looks only at your own `mix.exs`: a dependency that brings hob_dev
   into production is refused after the build. It only warns of what you can change after a release: the
   icon of a new project, no `description` in `mix.exs`, no signature.

Then `mix hob.release` does the same check, builds, and puts the packages in `dist/`. It prints each
file's size and SHA-256, what to know about it, and what nobody has checked. Add `/dist/` to
`.gitignore`.

## hob.exs

```elixir
import Config

config :hob_dev,
  publisher: "Example Co <hello@example.com>",
  categories: ["Office"],
  linux: [max_glibc: "2.35"],
  macos: [signing_identity: System.get_env("SIGNING_IDENTITY"), notary_profile: "notary"],
  windows: [rcedit: "C:/tools/rcedit-x64.exe"]
```

| Option | |
| --- | --- |
| `publisher` | Who people see as the app's maker. With an address, it is also the `.deb`'s maintainer |
| `categories` | [Menu categories](https://specifications.freedesktop.org/menu-spec/latest/category-registry.html) on Linux. `Utility` without them |
| `linux:` `maintainer` | The `.deb`'s maintainer, `"Name <address>"`, if it isn't the publisher |
| `linux:` `max_glibc` | Fail if the app needs a newer glibc than this |
| `macos:` `signing_identity` | The name of your Developer ID certificate |
| `macos:` `notary_profile` | The name you gave to `xcrun notarytool store-credentials` |
| `macos:` `entitlements` | Added to those Erlang needs: `%{"com.apple.security.device.camera" => true}` |
| `macos:` `usage_descriptions` | Why the app wants the camera and the like, by Apple's key |
| `macos:` `document_types` | What the app opens: `[%{name: "Note", extensions: ["note"]}]` |
| `macos:` `build_version`, `minimum_system_version` | `"42"`, and `"13.0"` unless given |
| `windows:` `rcedit` | Where `rcedit-x64.exe` is, if it isn't in `PATH` |
| `windows:` `scope` | `:user`, or `:machine` to install for everyone |
| `windows:` `sign` | The command that [signs](release-windows.md#signing), as a list with `"{file}"` or `"{files}"` in it |

- An option that isn't in this table is an error. One that is `nil` isn't set.
- **No passwords in this file.** A keychain profile's name is fine. So is a certificate's.
- The version, `description` and `homepage_url` come from `mix.exs`, the name and id from `identity/0`.
  That one is read in `:dev`, so it has to say the same in production.

## What the build does

- It runs `mix release` with `MIX_ENV=prod` in a program of its own, and compiles the app itself from
  the start. The release goes into a new folder, so nothing of an earlier one can get in.
- The build is in `_build/prod`, or in `hob_release_prod` in the folder that `MIX_BUILD_PATH` names. It
  may not be a link.
- If `mix.exs` has `releases`, the one named after the app is built, with the version of the project.
- If anything fails, there are no new packages and the exit status isn't 0. Packages from before stay.
- One run at a time in a project: a second one says so and stops.
- A run that is killed leaves a hidden folder `dist/.build-*`, which you can delete, and maybe its
  `mix release`, which goes on. Let that end before you start another.

## Without a signature

You can make macOS and Windows packages without a certificate, and the output says so each time:

- **macOS** tells people that Apple can't check the app for malicious software. They can open it only
  with *Open Anyway*, in System Settings under Privacy & Security
  ([Apple](https://support.apple.com/en-us/102445)).
- **Windows** shows "Windows protected your PC", and they have to choose *Run anyway*. Companies can
  forbid that ([Microsoft](https://learn.microsoft.com/en-us/windows/apps/package-and-deploy/smartscreen-reputation)).
