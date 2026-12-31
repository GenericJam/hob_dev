# Packaged apps carry the licences of what is in them

- Date: 2026-12-30
- Status: accepted

## Context

A packaged app ships Erlang/OTP, Elixir and the app's packages. `mix release` copies only `ebin`,
`priv` and `include`, so none of their licence texts came along (GenericJam/hob_dev#15). hob's native
library is the exception: its notices are in `hob_native`'s `priv`.

Where the texts are, checked for OTP 29.1.2 and Elixir 1.20.1:

- **Erlang/OTP: in no installation.** Looked at were one built by kerl, the builds for Ubuntu 24.04 and
  for macOS that `erlef/setup-beam` fetches, and Erlang's own zip for Windows. Only the source has them.
- **Elixir:** `LICENSE` is in the precompiled zip, but not the Unicode licence that is in the source.
- **Packages:** in the project's `deps/`, if the package has a licence file at all. `ecto`,
  `db_connection`, `nimble_pool` and others from Hex have none, only the name of a licence in their
  metadata.

## Decision

- **`HobDev.Release.Notices` makes one text, and each packager puts it in the app.** It lists what is in
  the release's `lib/` and its `erts`, and then gives each text once.
- **hob_dev brings the texts for Erlang and Elixir,** in `priv/notices`, for the versions in
  `.tool-versions`. A test fails when those move on, and the texts then have to be looked at again. A
  release with another version gets the same texts and a warning. Not read from the installation of
  Elixir either: the text would then depend on who installed it.
- **The parts inside OTP come from its own records:** the `vendor.info` files, the bill of materials
  `bom.spdx.json` of the release, and file headers. PCRE2, Ryu, AsmJit and Zstandard are always listed.
  zlib and OpenSSL are listed only if they are compiled in, which differs: in the builds above,
  OpenSSL is inside for macOS and Windows, zlib only for Windows. A string of the library's own in the
  file tells. The OpenSSL version isn't one: Erlang's code has that either way.
- **Texts from elsewhere than the two sources:** OpenSSL's from its tags `openssl-3.5.5` and
  `OpenSSL_1_1_1w`, the STL's from github.com/microsoft/STL at 37d575e, Unicode's from
  unicode.org/license.txt.
- **Packages are looked for through Mix,** when it runs, and else only in the release. Not found is a
  warning, not an error: the app still works, and the text says for whom a licence is missing.
- **Every file that is named like a licence or notice is taken,** also from the folders of a package,
  where C sources often bring their own. A `NOTICE`, or a licence further down, doesn't count as the
  package's licence. Another Mix project inside a package, such as an example, isn't looked into. A git
  dependency that is one folder of its repository gets the licence from above it, if that was fetched:
  with `sparse:` it isn't. For `hob_native` only its own licence and its notices are taken, as those already
  cover what is further down.
- **One module opens files, and only inside a folder that is trusted.** The text goes into a published
  app, and a package or a release can bring a link to anything on the computer that builds it. So
  `Notices.Files` follows every link itself, also those in the folders on the way, and refuses what is
  really outside the root, with a warning. The roots are the release, for everything in it; the folder of
  a package in `deps/` or of a path dependency; and for a git dependency its whole repository. A root may
  itself be a link: people link `deps/<name>` to a checkout, and the author's own `deps` folder and
  `mix.exs` are trusted. The first versions checked links where a file was read, and two reviews each
  found a way round that.
- **A file larger than 5 MB is left out,** with a warning.
- **Old licence files are read as Windows-1252** when they aren't UTF-8, which also covers Latin-1.
- **What is the app's own:** the application of Mix's project, all of an umbrella, and the application
  with the release's name if Mix doesn't know it for a dependency. They are named as not covered. So is
  a path dependency without a licence, but with a warning, because it may also be somebody else's code
  that was copied in. Licences found further down in it are kept. One with a licence file is a package
  like any other.
- **Warnings go where the packager has a place for them:** in `warnings` on Linux, in the log on macOS
  and Windows.
- **The place:** `/usr/share/doc/<package>/copyright` in the `.deb`, where Debian wants it. In the
  tarball it is inside the app's folder and not in `share/doc`, so that `install.sh` owns nothing more
  than before. On macOS it is in `Contents/Resources`, before signing; on Windows beside the launcher.
- **No page in the Windows installer.** Inno Setup's licence page asks people to accept what it shows.
  These are others' licences for the parts, not terms for whoever installs the app, and with hob the
  text has some 15,000 lines.

## Consequences

The text is a collection of what was found, not advice, and doesn't say that an app complies with
anything. It doesn't cover:

- the app's own licence, code, assets and `rel/overlays`;
- what a package compiles in or downloads without a licence file in its folder, such as the Rust crates
  of a NIF, other than hob's;
- the launcher for Windows, with the parts of Rust's standard library in it, and Microsoft's VC++
  runtime, which the Windows packager adds;
- wxWidgets and the libraries in it, `tablesorter` in `common_test`, and the H.248 modules in `megaco`,
  whose licence OTP's own source calls unknown: a release with one of these applications gets a warning;
- a licence that is only named in a README or in the head of a source file, or whose file is called
  something else, such as `MIT.txt` outside a folder `LICENSES`.

Moving to another OTP or Elixir means going through its records again.
