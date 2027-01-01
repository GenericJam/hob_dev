# hob_dev: agent instructions

You're in **hob_dev**, the development tools for hob, a desktop UI framework for Elixir drawn with
GPUI. Read this before changing anything.

**What is here:**

- `lib/hob/dev_server*` and `lib/mix/tasks/`: the MCP server, dashboard, smoke flows, monkey tester and
  recorder. Imported from hob with their history, so the modules are still `Hob.DevServer.*`; numbers
  such as #96 in their comments and commits are issues of GenericJam/gpui. The page is
  `docs/dev-server.md`.
- `mix hob.release` and `HobDev.Release`: from an app's project to finished packages. `docs/release.md`
  is for authors. An option of a packager is only reachable once `HobDev.Release.Config` knows it.
- `lib/hob_dev/release/`: the packagers. Their pages in `docs/` say what has never run on the system it
  is for. `priv/notices` has the licence texts of the OTP and Elixir in `.tool-versions`: when those
  change, go through the sources again, as `decisions/2026-12-30-licence-notices.md` says.
- `mix hob.host`, `hob.pair` and `hob.push`, over `HobDev.Host` and `HobDev.Push`: send modules into the app
  running here or on another machine of the network. `docs/push.md` is for authors. What the tasks need of
  hob is in `Mix.HobApp`. A change to a message needs a new `@version` in `HobDev.Push.Protocol`.

The README describes the goal; its Status section says what exists. Don't add modules, tasks or stubs
to stand in for what doesn't.

## Three repositories

Know which one to edit before you change anything.

| Repo | What lives here | Edit when |
| --- | --- | --- |
| **hob** | The runtime library: windows, drawing, events, menus, the Rust code, and the inspector that runs inside the app | An app behaves or looks wrong, or needs something in order to start |
| **hob_dev** | Development tools: MCP server, dashboard, smoke flows, monkey testing, recorder, coverage, pushing to other machines | Launching, driving, inspecting or testing an app from outside it |
| **hob_new** | The project generator and its templates | What a new project contains |

- **An app must start and run without hob_dev.** If a fix here is what makes an app open its window,
  it's in the wrong repository. See
  `decisions/2026-12-30-hob-dev-is-a-separate-development-package.md`.
- One fix often needs more than one repository. Check all three before calling it done.
- When in doubt about a design, do what mob does. `mob_dev` is the counterpart of this repository.
- Status lives in GitHub issues. Decisions live in `decisions/`.

## Tests are part of the change

- New behaviour ships with a test. That includes Mix tasks, build helpers and error messages.
- **The test must fail if the fix is reverted.** Revert it and look. A test that passes either way is
  worse than none, because it gets cited as evidence.
- **Property tests from the start** (`stream_data`). Anything that parses, validates, encodes, orders
  or keeps history gets at least one `property`, in the same file as its example tests. Name the
  invariant in the title. Generators for shared shapes go in `test/support/`. When a property finds a
  failure, keep that case as an ordinary test too.
- **`mix ci` doesn't test the Windows launcher.** After changing `priv/windows_launcher`, run
  `cargo test --locked` there, and `cargo check --locked --target x86_64-pc-windows-gnu` for the part
  that only Windows runs.

- **Never load a damaged module, in a test or an experiment.** The VM doesn't check code: one changed
  byte made it take 51 GB and took the owner's desktop down. Test that it is refused before loading.
- Limit the memory of anything that could grow without bound: fuzzing, damaged input, deliberate
  breaks that may loop.
- **`HobDev.Host` listens on loopback, or on a private address when it is asked to at that start.** Never
  on a public one or on all of them, and never by default or from a setting. Nothing sent before a key is
  trusted may let anyone check a guess at the pairing words. Read
  `decisions/2026-12-30-three-words-pair-two-machines.md` before changing either.
- **A test listens on loopback**, or in a network of its own (`Target.start_vm_in_own_network/1`). Where the
  system doesn't allow that, those tests are skipped. In CI `HOB_DEV_NETWORK_TESTS=required` makes that a
  failure.
- The tasks for other machines are tested as people run them, in projects that
  `HobDev.TestSupport.ScratchApp` makes. An edit there has to change a file's size, or Mix may miss it.
- **A test writes nowhere but in its own folder.** Whatever it starts gets a `HOME` and `XDG_*` of its
  own, `XDG_RUNTIME_DIR` included, or it lands in the folders of whoever runs the tests.
- Tests that need one system's tools skip on the others (`@moduletag skip:`). Those of the Linux
  packager and of `mix hob.release` need `dpkg-dev`, `binutils` and a C compiler. What stands in for
  Apple's and Windows' tools is in `test/support/release_stand_ins.ex`.
- **`mix ci` passes on Windows too**, and CI runs it there. Few users may make links on Windows: a test that
  needs one has `@tag skip: Files.no_links()`, and makes a relative one with `Files.link!/2`. Windows has no
  modes: put what a test says of them in a test of its own and skip that there. For a folder that can't be
  written to, use `Files.while_unwritable/2`, which works on every system.

### End-to-end tests

`test/e2e` starts real hob apps with real windows. `mix ci` and CI leave these out: they need
`hob_native`'s Rust library and hob's examples, which the `hob` dependency doesn't bring. Run them after
changing the launcher, the tasks, the tools or the version of hob, with a checkout of
[hob](https://github.com/GenericJam/hob) at the tag of the version in `mix.lock`:

```bash
# Needs Rust, and takes minutes the first time.
(cd ../hob && mix deps.get && RUST_FONTCONFIG_DLOPEN=1 MIX_ENV=e2e mix compile)
# On macOS and Windows; opens windows.
HOB_CHECKOUT=../hob mix test --only e2e
```

On Linux give them a display of their own and the software renderer, or they open windows on yours:

```bash
HOB_CHECKOUT=../hob XDG_RUNTIME_DIR=$(mktemp -d) LIBGL_ALWAYS_SOFTWARE=1 \
  VK_DRIVER_FILES=/usr/share/vulkan/icd.d/lvp_icd.json \
  env -u WAYLAND_DISPLAY xvfb-run -a dbus-run-session -- mix test --only e2e
```

The name of the `lvp_icd` file differs between distributions. Three tests are for one system each:
`os_a11y_atspi_e2e_test.exs` runs on Linux with `at-spi2-core`, `os_a11y_e2e_test.exs` and
`visible_window_e2e_test.exs` on Windows. The rest is written for all three; hob ran it on Linux and macOS,
never on Windows. Without `HOB_CHECKOUT` the tests fail; they don't skip.

### The hob dependency

hob comes from Hex. `HOB_CHECKOUT=../hob` before any `mix` command uses that checkout instead, for a
change that needs both. Merge and publish hob's half first, then ask for that version in `mix.exs`, run
`mix deps.update hob` and the end-to-end tests. CI knows only what is on Hex.

`HobDev.*` must not use `hob`: the packagers and the push code work without it.

## Verify effects, not exit codes

- "The command returned 0" and "the function returned `:ok`" say that nothing complained. Check the
  thing itself: the window is there, the text changed, the module on the target is the new one.
- A tool written here reports success only for an effect it observed. If it can't observe it, it says
  so.
- Read the app's state through the inspector first. Use a screenshot when the question is how
  something looks.
- If you can't check something, say that you didn't.

## Trust the instrument last

- A result better than theory allows is a bug in the measurement. Find it before reporting.
- A check must fail loudly when its own setup didn't happen. A smoke run against yesterday's build
  passes for the wrong reason.
- Confirm a surprising result with something you didn't build.
- When a published number turns out wrong, correct it where it was published and say what was wrong.

## Publishing a release

1. Set `@version` in `mix.exs`, name the version in `CHANGELOG.md` and in the install lines of the
   README and `docs/dev-server.md`, and merge that with green CI.
2. Tag that commit of `main`: `git tag v<version> && git push origin v<version>`. A tag is never moved.
3. `gh workflow run hex.yml -R GenericJam/hob_dev --ref v<version>`. It refuses anything but the tag of
   the version. Hex may hold the package until an owner approves it under **Staged releases** on
   https://hex.pm/dashboard; the workflow waits for an hour and can be started again.
4. Try it in a new app that names only packages from Hex.

## Before you commit

```bash
mix ci   # compile without warnings, format, credo --strict, ex_dna, test
```

All of it, over the whole tree. When dependencies change, also run
`mix do app.start + deps.audit`, as CI does. `mix setup` turns on the pre-push hook; every clone
needs it once.

Then ask about `decisions/`, in both directions:

1. **Does this need a record?** Yes, if someone would ask in six months why it is like this, and
   above all if it goes against what an agent would do by default.
2. **Does this make an existing record false?** Search `decisions/` for what you changed. A record
   that claims something the code no longer does is worse than none.

One file per decision, `decisions/YYYY-MM-DD-slug.md`: title, `- Date:`, `- Status:`, `## Context`,
`## Decision`, `## Consequences`. Append and never rewrite. A changed decision gets a new file, and
the old one's status becomes `superseded by <file>`. The other edit allowed in place is correcting a
factual error, with a note of what was wrong.

User-visible changes go under Unreleased in `CHANGELOG.md`.

## Adversarial review

Work that changes behaviour is reviewed twice by a **separate agent**, told to find defects and not to
approve. Rereading your own work doesn't count: what is wrong is usually your idea of the change.

- **Before the commit:** give it the diff with its base, what the change claims, and what you are
  least sure of. Ask for `file:line` on every finding, ranked, with what it verified kept apart from
  what it assumes.
- **Before the merge:** give it the pull request and ask for a verdict, merge or don't. Check for
  yourself that CI is green on the last commit, that the branch isn't behind `main`, and that claims
  about the other repositories are true now.

Act on the findings, or say why not. Skip it for formatting, typos and version bumps, but never
because the change is large.

## Don't write this

`mix credo --strict` with ExSlop catches much of it. Don't write it in the first place.

- **Errors:** no `rescue _ ->` that returns `nil` or a vague error, no log-and-continue, no `rescue`
  around code that doesn't raise. Rescue the specific exception or let it crash.
  ExSlop 0.4.5 catches a blanket `rescue` inside `try` but not one directly under a `def`, so look
  for those yourself.
- **Validation:** check input at the edges (arguments, files, the network), not between internal
  functions.
- **Data:** one key type per map, normalised at the edge. No GenServer that only wraps a map.
- **Enum:** use the function that exists: `Enum.reject`, `Enum.empty?`, `Map.new`, `Enum.map_join`,
  `Enum.sum`, `Enum.sort(list, :desc)`.
- **`with`:** no `else err -> err`.
- **Names:** no locals that shadow `Kernel` (`length`, `node`, `max`), no rebinding of parameters.
- **Comments and docs:** say why, never what. No "This module provides", no step numbers, no narration,
  no empty Parameters and Returns sections.
- **Scope:** nothing that wasn't asked for, and no abstraction for a single caller.

## Writing

Plain and short. No marketing and no emoji. Never say that something works when it doesn't: the
README separates what exists from what is planned, so move a thing across in the commit that makes it
true.

## Keep this file current

When you change something this file describes, change the file in the same commit. When something
catches you out that a rule here would have prevented, add the rule.
