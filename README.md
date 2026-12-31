# hob_dev

Development tools for [hob](https://github.com/GenericJam/hob), a framework for desktop apps in
Elixir, drawn with GPUI. hob is the desktop sibling of [mob](https://github.com/GenericJam/mob), and
hob_dev is to hob what mob_dev is to mob.

## Status

**The development server, packaging, and pushing changes to other machines exist.** The first version,
0.1.0-rc.1, is for trying it out: names can still change. The commands for pushing came after it.

- `mix hob.server`, `hob.smoke`, `hob.monkey`, `hob.record` and `hob.gen.flow_test` start, drive and
  test hob apps on this machine; see
  [docs/dev-server.md](https://github.com/GenericJam/hob_dev/blob/main/docs/dev-server.md). They came
  from hob's repository. Since the move they have run on Linux and macOS, **but not on Windows**.
- `mix hob.release` checks an app, builds its production release and makes the packages for the system
  it runs on, with the three packagers below. It has run on Linux and macOS, each with an app that
  has a window. **It hasn't run on Windows**; see
  [docs/release.md](https://github.com/GenericJam/hob_dev/blob/main/docs/release.md).
- `HobDev.Release.MacOS` makes a macOS app bundle from a finished `mix release`, with the steps to
  sign, notarize and wrap it. It works on a Mac with a signature for that Mac only. **Signing for
  other Macs and notarizing haven't been tried yet**; see
  [docs/release-macos.md](https://github.com/GenericJam/hob_dev/blob/main/docs/release-macos.md).
- `HobDev.Release.Windows` makes a folder, a zip and an installer from a finished `mix release`. **It
  has not run on Windows yet**; see
  [docs/release-windows.md](https://github.com/GenericJam/hob_dev/blob/main/docs/release-windows.md).
- `mix hob.host` starts an app on another machine of the same network, `mix hob.pair` pairs the two with
  three words, and `mix hob.push` sends what you changed into the running app, which keeps its state.
  **They have only been tried on one Linux machine**, not between two, and with an app that opens no
  window; see [docs/push.md](https://github.com/GenericJam/hob_dev/blob/main/docs/push.md).
- `HobDev.Release.Linux` makes a `.deb`, and a tarball that installs without root, from a finished
  `mix release`. A tarball's app has opened its window. **It hasn't been tried with `apt`**; see
  [docs/release-linux.md](https://github.com/GenericJam/hob_dev/blob/main/docs/release-linux.md).

Nothing else described on this page is implemented here yet.

- Bringing logs, screenshots and the inspector back from another machine is a plan.
- The order of work is in the [roadmap](https://github.com/GenericJam/hob/issues/1): one machine
  for three systems is step 5.

The rest of this page also describes where the project is going, and says so where it does.

## What it is for

You would want hob_dev if you write a hob app and want to:

- let a coding agent start the app, click and type in it, and see the result;
- keep a set of recorded flows that must still work before you release;
- work at one computer and see your change on Linux, Windows and macOS (so far tried on Linux only).

### Only for development

hob_dev is a separate package, so none of it ends up in what your users install. The rule is that
**an app must start and run without hob_dev**. Anything an app needs to open its windows belongs in
hob. The [decision record](https://github.com/GenericJam/hob_dev/blob/main/decisions/2026-12-30-hob-dev-is-a-separate-development-package.md)
says why, and what went wrong when an earlier project broke the rule.

Add it to the dependencies of your app, next to hob:

```elixir
{:hob_dev, "~> 0.1.0-rc.1", only: :dev, runtime: false},
# The HTTP server of `mix hob.server`; the other tasks don't need it.
{:bandit, "~> 1.5", only: :dev}
```

If your app takes `:hob` from a folder or from git, that line needs `override: true`, because hob_dev
names hob too.

## What it inherits

These come from `gpui_dev`, the tools of the GPUI fork that hob started from, and work here:

- **An MCP server.** An agent launches, stops and restarts apps, reads their output, and uses the
  inspector inside the app: read the window as an accessibility tree, find an element by role and
  name, click, type, drag, wait for something to appear, take a screenshot.
- **A dashboard** in the browser: running apps, their windows, logs and recorded traces.
- **Smoke flows.** Steps and expectations in a JSON file, replayed against a fresh app. A failure
  keeps a trace with screenshots from before and after each step.
- **Monkey testing.** Random input from a seed until something breaks, then the steps that led there
  as a flow you can replay.
- **A recorder.** Use the app by hand and get a flow.
- **Coverage** of what the smoke and monkey runs exercised.

## One machine, three systems

The first step exists, and the second as far as loading into the running app. Neither has been tried between
two machines: see Status. The rest is planned.

You edit on one machine. Each other system you support, a real computer or a virtual machine, runs a
small host program. It has to run inside the logged-in desktop session, because a program started
from outside it, over SSH for example, generally can't open a window the user can see.

From the development machine, hob_dev then:

1. compiles the project and sends each target only the modules that changed;
2. starts the app there, or loads the modules into the running one;
3. brings logs, screenshots and the inspector back, so that the same smoke flow can run on all three.

Compiled Elixir modules run on every system, which is what makes this possible. **Native code
is not.** A change to Rust code, or to a dependency with a NIF, still has to be built for each
system, on the target or in CI. Pushing modules doesn't replace that.

A target accepts code only from machines it is paired with. It shows three words, which you type on
your machine, once. It listens on a private address, and only when it is started to do so. The
[decision record](https://github.com/GenericJam/hob_dev/blob/main/decisions/2026-12-30-three-words-pair-two-machines.md)
says why, and what someone else on the network can and can't do.

## Commands

These exist. All but the last three are for apps on this machine:

| Command | What it does |
| --- | --- |
| `mix hob.server` | Starts the MCP server and the dashboard |
| `mix hob.smoke` | Replays the smoke flows against a fresh app |
| `mix hob.monkey` | Drives the app with random input until something breaks |
| `mix hob.record` | Records what you do in the app as a flow |
| `mix hob.gen.flow_test` | Writes a flow as an ExUnit test |
| `mix hob.release` | Makes the packages people install, for the system it runs on |
| `mix hob.host` | On a target: starts the app, and takes changes from machines that are paired |
| `mix hob.pair` | Pairs this machine with a target, once, and lists the targets |
| `mix hob.push` | Compiles, and sends the changed modules into the app on the targets |

`mix hob.inspect` and `mix hob.doctor` come with `hob` itself.

**These are planned**, and names and options may change:

| Command | What it is meant to do |
| --- | --- |
| `mix hob.smoke` on targets | Replay the smoke flows on the connected targets too |
| `mix hob.connect` | Connect to an app running on a target |
| `mix hob.doctor` for targets | Check the targets, not only this machine, for what development needs |

## Related repositories

- `hob`: the library an app is built with.
- `hob_dev`: this one.
- `hob_new`: the generator for new projects.

## Working on hob_dev

With the Erlang and Elixir versions in `.tool-versions`:

```bash
mix setup   # fetch dependencies, turn on the git hooks
mix ci      # every check that CI runs, except the dependency audit
```

[AGENTS.md](https://github.com/GenericJam/hob_dev/blob/main/AGENTS.md) has the rules for changes, for
people and agents alike, and says how to run the tests that open real windows.

## Licence

MIT. See [LICENSE](https://github.com/GenericJam/hob_dev/blob/main/LICENSE). The development server
and its tools started in Danila Poyarkov's GPUI for Elixir.
