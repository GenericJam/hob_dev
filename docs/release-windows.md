# Packaging for Windows

`HobDev.Release.Windows.package/3` turns a finished `mix release` into a folder, the same folder as
a zip, and an installer.

**None of this has run on Windows yet.** It was written on Linux from the packaging of two apps that
ship on Windows. There, under Wine, the real Inno Setup made an installer that installed, updated and
removed a small app, and the launcher and the batch files were tried. Wine isn't Windows: it has no
PowerShell, which stops a running app, and its `cmd.exe` reads the options in a release's
`elixir.bat` only after those lines are rewritten for it.

## What you need

A 64-bit Windows machine: `mix release` can't make a Windows release anywhere else.

| Tool | For |
| --- | --- |
| [Rust](https://rustup.rs), MSVC toolchain | the launcher |
| Visual Studio Build Tools, "Desktop development with C++" | linking it, and the VC++ runtime DLLs |
| [rcedit](https://github.com/electron/rcedit/releases) | the icon and name of the running program |
| [Inno Setup](https://jrsoftware.org/isinfo.php) 6.3 or later | the installer |
| Windows SDK | taking Erlang's signature off its program, signing, MSIX |

All but rcedit are found where their installers put them. The two apps used rcedit 2.0.0, whose
`rcedit-x64.exe` has the SHA-256
`3E7801DB1A5EDBEC91B49A24A094AAD776CB4515488EA5A4CA2289C400EADE2A`.

## Making the packages

[`mix hob.release`](release.md) builds the release and leaves the installer and the zip in `dist/`, with
the options from `hob.exs`. In the examples below, `rcedit` stands there by itself, without `tools`. What
the task calls is:

```elixir
app = %HobDev.Release.App{
  name: "My Notes", otp_app: "my_notes", version: "1.2.3",
  identifier: "com.example.my-notes", publisher: "Example Co",
  release_dir: "_build/prod/rel/my_notes", icons_dir: "priv/branding/generated"
}

HobDev.Release.Windows.package(app, "dist", tools: %{rcedit: "C:/tools/rcedit-x64.exe"})
```

Called like this, `dist` then holds `My Notes/`, `My Notes-windows-x64.zip` and `My Notes-Setup.exe`, and the
`installer.iss` the last was made from. In file names, characters that Windows, a batch file or Inno
Setup would misread become `_`: "My Notes (Beta)" is installed in `My Notes _Beta_`. The release
itself isn't changed.

- `My Notes.exe` is the launcher: no console window, and one instance. Opening the app again brings
  its window forward. If the app doesn't start, a message box says what it printed.
- The running program is `erts-*\bin\my_notes.exe`, a copy of `erl.exe` with your icon and name.
- `launcher.cfg` tells the launcher what to start. Without it, it says so and stops.
- `THIRD-PARTY-NOTICES.txt` has the licences of Erlang, Elixir and the packages in the release. The
  packages' come from the project's `deps`, so call `package/3` from the project, with Mix running. It
  logs a warning for each package without a licence file, or calls the function you give as `warn:` with
  it; `mix hob.release` prints them with the others. `HobDev.Release.Notices.collect/1` returns the
  same warnings. Not covered are, among others, your app's own licence, the launcher and the VC++
  runtime: see [the decision record](https://github.com/GenericJam/hob_dev/blob/main/decisions/2026-12-30-licence-notices.md). The installer
  installs the file but shows no page with it.

What the app prints goes to `%LOCALAPPDATA%\my_notes\Logs\console.log`; a crash dump and
`launcher.log` go beside it. That is `:filename.basedir(:user_log, "my_notes")`.

## Your own settings

Erlang distribution is off, so no `epmd` runs and nothing can connect to the app. It also means that
`bin\my_notes.bat stop` can't reach it. Your `rel/env.bat.eex` runs after hob's lines and can
change them. `rel/vm.args.eex` is used as it is: a windowed app needs nothing special there.

A path that would pass 259 characters once installed is refused. An app can't start from a folder with
`&`, `^`, `%` or `!` in its path, for example under a user name with one: the batch files that
`mix release` writes misread them.

## The installer

It installs for one person, without an administrator, in `%LOCALAPPDATA%\Programs\My Notes`.
`scope: :machine` installs for everyone. There is a Start menu entry, and a desktop icon the user
can untick.

Windows recognises your app by an id made from `identifier`, so never change that. The shortcuts carry
`identifier` as their AppUserModelID. Give the running app the same one, in hob its identity's id, or
its window gets a taskbar button of its own that can't be pinned properly.

Before an update and after the user confirms an uninstall, the app is asked to close and stopped after
ten seconds. Only programs from its own folder are touched; when installed for everyone, that includes
other people's running copies. This takes PowerShell. Where that is blocked, the user is asked to close
the app; with nobody to ask, an update goes on and an uninstall stops. An update deletes the old `bin`, `lib`, `releases` and `erts-*`, and only in
the folder where this same app is installed. What the app keeps elsewhere, such as in
`%LOCALAPPDATA%\my_notes`, stays, also after uninstalling.

If you change `name`, updates stay in the old folder and the old shortcut and launcher remain.

## Signing

Without a signature, Windows warns people who download the installer. Pass the command you sign with,
as a list, with `"{file}"` where the path goes:

```elixir
sign: ["C:/sdk/signtool.exe", "sign", "/n", "Example Co", "/fd", "SHA256",
       "/tr", "http://timestamp.digicert.com", "/td", "SHA256", "{file}"]
```

It is run on every program and library in the package that isn't signed yet, and by Inno Setup on the
installer and the uninstaller. What Microsoft or somebody else has signed keeps that signature. If one is
still unsigned afterwards, there is no package. Batch files and the app's own code aren't signed.

With `"{files}"` instead, as an argument of its own, the command gets many files at once. That is faster
with `signtool`, which takes several.

A new signature doesn't end the warning at once: Windows waits until enough people have downloaded what you
sign. Always sign as the same publisher.

### Azure Artifact Signing

Microsoft's own service needs no certificate file and no hardware key. Its
[quickstart](https://learn.microsoft.com/en-us/azure/artifact-signing/quickstart) says who can use it and what
it costs, and how to make an account, have your identity checked and make a certificate profile. Nobody has
tried this with hob yet; the commands are [Microsoft's](https://learn.microsoft.com/en-us/azure/artifact-signing/how-to-signing-integrations).

1. Give yourself the role *Artifact Signing Certificate Profile Signer* on the account.
2. `winget install -e --id Microsoft.Azure.ArtifactSigningClientTools`
3. Save a `metadata.json`. It holds no secret. The endpoint is the one of your account's region:

   ```json
   {
     "Endpoint": "https://eus.codesigning.azure.net",
     "CodeSigningAccountName": "example-account",
     "CertificateProfileName": "example-profile"
   }
   ```

4. Put the command in `hob.exs`, with the folder of the client tools for `/dlib`:

   ```elixir
   sign: ["C:/sdk/x64/signtool.exe", "sign", "/fd", "SHA256",
          "/tr", "http://timestamp.acs.microsoft.com", "/td", "SHA256",
          "/dlib", "C:/client-tools/x64/Azure.CodeSigning.Dlib.dll", "/dmdf", "C:/keys/metadata.json",
          "{files}"]
   ```

5. Sign in with `az login`, then run `mix hob.release`.

Keep `/tr`: these certificates are valid for three days, and only the time stamp keeps a signature good after
that.

### Trying it without a certificate

One you make yourself shows that everything gets signed. Windows trusts it nowhere, so never give such a
package to anybody. In PowerShell:

```powershell
$c = New-SelfSignedCertificate -Type CodeSigningCert -Subject "CN=Only a try" -CertStoreLocation Cert:\CurrentUser\My
$c.Thumbprint
```

Sign with `["C:/sdk/signtool.exe", "sign", "/sha1", "THE_THUMBPRINT", "/fd", "SHA256", "{files}"]`, and delete
the certificate afterwards: `Remove-Item "Cert:\CurrentUser\My\$($c.Thumbprint)"`.

## MSIX and the Microsoft Store

There is no function that makes an `.msix`, only its manifest:

1. Copy `dist/My Notes`, or unpack the zip that `mix hob.release` makes, to a folder of its own.
2. Write the result of `HobDev.Release.Windows.Files.msix_manifest(app, publisher: "CN=...")` there
   as `AppxManifest.xml`. For the Store, take `:publisher`, `:identity_name` and `:publisher_name`
   from Partner Center, under Product identity.
3. Add `Assets\` with `Square44x44Logo.png`, `Square150x150Logo.png`, `Wide310x150Logo.png` (310 by
   150) and `StoreLogo.png` (50 by 50).
4. `makeappx pack /d <folder> /p MyNotes.msix /o`

For sharper images on scaled displays, name them `Square44x44Logo.scale-200.png` and so on, and
index them with `makepri`. Index a folder holding only the manifest and `Assets`, and delete
`<packaging>` from the `priconfig.xml` that `makepri createconfig` writes: with it, each scale goes
into a file of its own, which a single package can't use.

- The Store signs what you upload. Anywhere else, sign with a certificate whose subject is exactly
  `:publisher`.
- The Store wants a version of 1.0.0 or higher. `1.2.0-rc.1` and `1.2.0` are both `1.2.0.0`, so the
  release doesn't update the candidate.
- Windows gives a package its own `%LOCALAPPDATA%`, and deletes it when the app is removed.
