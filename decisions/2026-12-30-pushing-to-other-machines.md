# Pushing code to other machines through a session host

- Date: 2026-12-30
- Status: proposed
- Roadmap: [GenericJam/gpui#150](https://github.com/GenericJam/gpui/issues/150), step 5

## Context

`hob` apps are desktop apps drawn with GPUI on Linux, macOS and Windows. `GPUI.Remote` is not
carried over (`hob/decisions/2026-12-30-no-remote-displays.md`): the app must run on the target
system itself so its files, menus, accessibility tree, dialogs and GPU path are that system's own.

`hob_dev` is a separate development-only package
(`decisions/2026-12-30-hob-dev-is-a-separate-development-package.md`). One development machine
should be able to edit an app once, push changed Elixir modules to targets on Linux, macOS and
Windows, start or reload the app there, and read logs, screenshots and inspector output back so the
same smoke flow runs on all three.

Three existing pieces shape this proposal:

- **`mob_dev`** (the mobile counterpart): `MobDev.HotPush` pushes only runtime-dependency `.beam`
  files and refuses to reload changed NIF modules; `MobDev.Attest` verifies `module_info(:md5)` on
  the running VM against `:beam_lib.md5/1`; `MobDev.DistCookie` replaces a shared cookie with a
  per-app owner-only secret and never tries a public default; `MobDev.AppConfig` ships config as a
  generated module; `2026-09-06-mob-dev-kills-only-what-it-installed.md` forbids killing processes
  the tool did not start; `2026-05-26-elixir-version-skew-warning.md` and
  `2026-06-06-bundle-toolchain-elixir-stdlib-on-skew.md` document Elixir version skew failures.
- **The fork's inspector server** (`apps/gpui/lib/gpui/inspector/server.ex`): listens on
  `127.0.0.1:<port>`, requires a random per-launch token from an owner-only JSON file, and serves
  commands including `aria_snapshot`, `click`, `screenshot`, `run_flow`, `health` and `logs`.
- **`mob_pair`** (referenced from `mob/guides/packages.md`; the `mob_pair` repository is not
  checked out in this workspace): pairs sibling BEAM apps with a QR link or typed code (SRP-6a),
  pinned mutual TLS 1.3, per-peer credentials and mDNS.

## Decision

### 1. A small host program inside the target's logged-in desktop session

Each target runs a small `hob_dev` host process started inside the logged-in user's desktop session
(for example from a terminal, a macOS LaunchAgent in the Aqua session, a Windows Startup shortcut or
Scheduled Task set to "Run only when user is logged on", or a Linux desktop autostart entry).

**SSH alone cannot do this:**

- **Windows:** an SSH logon runs in a non-interactive session (Session 0 or detached logon) with no
  access to the interactive desktop `WinSta0\Default`. Programs started there cannot open visible
  windows or capture them.
- **macOS:** an SSH session sits outside the user's Aqua bootstrap namespace. It lacks direct
  WindowServer access and the GUI session's TCC grants (Accessibility, Screen Recording).
- **Linux:** an SSH shell normally has no `DISPLAY`, `WAYLAND_DISPLAY`, `XDG_RUNTIME_DIR` or
  `DBUS_SESSION_BUS_ADDRESS`.

The host runs in the logged-in session, holds no dependency on `hob` inside the target app, and
tracks the OS PIDs it starts. Following `mob_dev`'s rule, it stops only processes it launched.

### 2. What travels over the channel

All traffic between the development machine and a target shares one authenticated connection:

- **Changed `.beam` files:** selected by content hash (ignoring debug-info and compiler-cache
  noise where sound; see `HobDev.Push.Manifest`), verified by raw SHA-256 and internal module name
  before loading, and loaded in place via `:code.load_binary/3` (or written to disk for restart).
  Deleted modules are removed only if they are in the host's managed set and soft-purge cleanly.
- **`priv/` files (planned):** relative paths only, rejecting `..`, absolute paths, drive letters,
  and symlink escapes, synced by SHA-256 and written atomically next to the app's staged beams.
- **Configuration (planned):** evaluated on the dev machine and shipped as a generated config
  module (the `MobDev.AppConfig` pattern), with the same caveat: `System.get_env/1` in `runtime.exs`
  reads the dev machine's environment, not the target's. Config changes take effect on app restart.
- **Commands:** handshake/version check, pairing, manifest read, push/delete/load modules, status
  (including loaded `module_info(:md5)` for attestation); planned: start, stop, restart app.
- **Logs (planned):** bounded streaming of stdout/stderr and `Logger` output from launched apps.
- **Inspector traffic (planned):** `GPUI.Inspector.Server` stays on `127.0.0.1:<port>` with its
  per-launch token on the target. It is never bound to a LAN interface. The host reads the target's
  endpoint file and proxies inspector commands over the authenticated channel; screenshots travel as
  raw PNG bytes inside framed replies instead of opening a second port.

### 3. Transport and security

This channel intentionally executes code it receives. It must authenticate both sides, reject
unpaired or wrong-key callers before reading payloads, resist tampering and truncation, avoid
exposing arbitrary Erlang term decoding, and work on Windows without administrator setup.

Comparison of the three candidate transports:

| Option | Auth and pairing | Windows friction | Attack surface and protocol |
| --- | --- | --- | --- |
| SSH tunnel with keys | Strong crypto; reuses SSH keys, no built-in target pairing UX | High: OpenSSH Server is optional, disabled by default, needs admin setup, `administrators_authorized_keys` ACLs, and shell quirks (`cmd` vs PowerShell) | Still needs a session host on loopback and a framing protocol on top; SSH alone cannot open GUI windows |
| Erlang distribution over TLS (`inet_tls`) | Mutual TLS + cookie; no built-in pairing ceremony | Medium-high: needs EPMD (port 4369, firewall rule, collisions when two apps run) or custom `-epmd_module`, `-ssl_dist_optfile` and cookie file management | Unrestricted RPC/ETF access across the whole VM, no command allowlist, no per-frame size cap, opaque failures on OTP mismatch |
| **Mutual TLS 1.3 with pinned Ed25519 keys + framed binary protocol (recommended)** | Native pairing ceremony with one-time secret + cert fingerprint pinning; strict mutual auth thereafter | Low: OTP ships `:ssl`, `:crypto` and `:public_key`; one TCP port, zero external binaries, no admin install, no EPMD | Minimal: explicit binary tags, strict size limits before body read, zero `:erlang.binary_to_term`, zero atom creation from network input, structured version-mismatch reply before any push |

**Recommendation: mutual TLS 1.3 with pinned self-signed Ed25519 certificates and a custom
length-prefixed binary protocol.**

Why it fits `hob_dev` better than `mob_dev`'s choice: `mob_dev` talks to phones over local USB
`adb forward` / `devicectl` tunnels to an app that already runs a BEAM and registers with EPMD. On
the desktop there is no `adb`, Windows has no built-in SSH server enabled, and the host runs next
to the app rather than inside it.

**Pairing protocol:**

1. On first start the host generates an Ed25519 keypair and self-signed X.509 v3 certificate, stored
   owner-only under `:filename.basedir(:user_data, "hob_dev")` (`0700` directory, `0600` files on
   Unix; user-profile ACLs on Windows).
2. The target operator opens pairing mode in the logged-in session. The host generates a single-use
   128-bit random secret with a short TTL (default 5 minutes) and attempt cap (default 5), and shows
   a pairing URI: `hob-pair://<host>:<port>/<host_cert_sha256_hex>/<secret_hex>` (and later a QR
   code).
3. The dev client parses the URI, pins `host_cert_sha256`, generates or loads its own Ed25519
   identity, connects over TLS 1.3, and sends `pair_request` carrying
   `HMAC-SHA256(secret, "hob-pair-v1" <> host_fp <> client_fp)` and a label.
4. While pairing is open, an unpinned client connection is tagged `:pairing` and may send only
   `pair_request`; any other message is rejected and closes the socket. On a valid constant-time
   proof match, the host consumes the pairing secret, closes pairing mode, and pins `client_fp` in
   its trusted peer store. On failure, it decrements `attempts_left`, closes pairing at zero, and
   drops the socket.
5. Every later connection requires mutual TLS 1.3 with exact SHA-256 certificate pinning on both
   sides (`verify: :verify_peer`, `fail_if_no_peer_cert: true`, `:crypto.hash_equals/2`).

A bare 6-digit code sent over unverified TLS is vulnerable to active MITM and guessing. The URI
above avoids both because the host fingerprint is out-of-band and the secret is 128-bit, single-use
and bound to both certificate fingerprints. If human-typed short codes are wanted later, adopt
SRP-6a pairing (matching `mob_pair`) rather than sending a short code directly.

**Wire format:**

Every frame is `<<"HOBP", proto_version::8, kind::8, length::32-big, payload::binary-size(length)>>`.
Receivers validate magic, protocol version and `length <= max_frame_size` (default 16 MiB) on the
10-byte header before reading the payload. Truncation mid-frame returns `{:error, :truncated}`.
Decoding rejects trailing bytes, invalid UTF-8, invalid booleans and oversized counts or strings.
No `:erlang.binary_to_term/1` is used and no atoms are created from wire input.

**Limitations to acknowledge:**

- We maintain the small framed protocol and peer-pin store ourselves instead of reusing `:rpc`.
- On Windows, LAN connections still need one inbound firewall allow rule for the host's TCP port.
  A future reverse-connect mode (target connects out to dev machine) can remove that requirement if
  corporate firewalls block inbound traffic.
- There is no interactive IEx shell over this transport; SSH remains optional for shell debugging.

### 4. Versions that must match and how mismatches are reported

Immediately after TLS handshake and before any manifest, module push or delete, the client sends
`hello` carrying its version record. The host compares it against its own and replies with
`hello_reply` containing `status` (`:ok`, `:warning` or `:error`) and structured mismatches
(`field`, `expected`, `actual`, `severity`, `message`). Even if a client ignores an `:error` reply,
the host refuses `manifest_request`, `push_modules`, `delete_modules` and `status_request` on that
connection until a compatible `hello` succeeds.

Rules:

- **Protocol version:** exact match required (`:error`).
- **OTP release (major):** exact match required (`:error`). Bytecode compiled on OTP N may fail or
  behave differently on OTP M.
- **Elixir version:** `major.minor` mismatch is `:error` (macros and compiler-emitted internals
  such as `Enum.__in__/2` move across minor versions, as `mob_dev` hit). Patch or pre-release skew
  within the same `major.minor` is `:warning`, because bytecode is normally compatible while
  pre-release internals can still shift (as `mob_dev` hit between `1.20.0-rc.5` and `1.20.0`).
- **Native library and NIF ABI:** when either side declares a `native_lib`
  (`version`, `variant` such as `gpui_component-inspect`, `sources_digest`), any mismatch in
  `version`, `variant`, `sources_digest` or `nif_version` is `:error`, naming both values and
  saying the native library must be rebuilt on that target.
- **System architecture (`arch`):** expected to differ across Linux, macOS and Windows; never a
  mismatch.

### 5. What still has to be built on the target

Pushing `.beam` files does not replace native compilation:

- `hob`'s Rust NIF (`gpui_nif`) and any dependency NIFs (for example `exqlite`).
- The target's OTP/Elixir runtime (matching major OTP and `major.minor` Elixir) and the `hob_dev`
  host program itself.
- Platform packaging, signing and notarisation (roadmap step 6).

Any `.beam` whose `ImpT` chunk imports `{:erlang, :load_nif, 2}` is treated as a NIF module (same
rule as `MobDev.HotPush.loads_nif?/1`). If the target does not have it loaded yet, the host loads it
once; if it is already loaded with a different `module_info(:md5)`, the host leaves the old module in
place and reports it in `not_reloaded`, because reloading requires restarting the app after a
native rebuild.

### 6. How one smoke flow runs on three systems

1. Developer runs `mix hob.smoke --targets linux,macos,windows` (planned).
2. Each target uses the same flow JSON. The runner sends inspector commands over each target's
   authenticated mTLS host connection; the host forwards them to `127.0.0.1` `GPUI.Inspector.Server`
   on that target.
3. Screenshot expectations compare against per-platform baselines already used by the fork:
   `test/screenshots/<name>-<darwin|linux|windows>.png` (with `@2x` for 2x displays).
4. Each target checks app health and module attestation (`module_info(:md5)` against the pushed
   manifest). Any failed, unreachable or skipped target fails the overall command and copies its
   trace back to `_build/hob_smoke/<target>/<flow>-<hash>/`.

## What exists in this change vs what is planned

Implemented and tested on loopback with two OS BEAM processes:

- `HobDev.Push.Version` (version comparison and mismatch messages)
- `HobDev.Push.Manifest` (app runtime module discovery, noise-ignoring content hash, raw SHA-256,
  `:beam_lib.md5/1`, NIF detection)
- `HobDev.Push.Diff` (deterministic `send` / `delete` computation and `apply_diff/3`)
- `HobDev.Push.Identity` (Ed25519 self-signed X.509 v3 cert generation, owner-only storage, pinning
  `verify_fun`, pairing URI codec and HMAC proof)
- `HobDev.Push.Protocol` (framed wire codec with size caps, safe decoding, no `binary_to_term`, no
  dynamic atom creation)
- `HobDev.Host` and `HobDev.Push` (pairing, strict mutual TLS 1.3, version gating, hash and module
  name verification, hot loading with NIF reload guard, safe managed-only soft-purge deletion, status
  with loaded MD5s)

Not implemented yet (planned):

- `priv/` sync, generated config module delivery, app start/stop/restart lifecycle, log streaming
- Inspector proxy to `127.0.0.1` `GPUI.Inspector.Server` and raw PNG screenshot forwarding
- Persistent peer-store UX, revocation CLI, mDNS discovery, QR code rendering, SRP-6a typed codes
- `mix hob.host`, `mix hob.push`, `mix hob.connect`, multi-target `mix hob.smoke`
- Real Windows and macOS session-launch integration and firewall guidance

## Consequences

- Zero external binaries or admin setup are required on Windows, macOS or Linux for the transport.
- Version skew is caught with a readable message before any bytecode is sent or loaded.
- `GPUI.Inspector.Server` remains loopback-only and `hob` stays free of `hob_dev`.
- We own the framed wire codec and peer-pinning code; changes to the protocol bump `proto_version`
  and must be reflected in both `HobDev.Host` and `HobDev.Push`.
- If human-typed short pairing codes become necessary, add SRP-6a (following `mob_pair`) in a new
  decision record rather than weakening the current pairing URI.
