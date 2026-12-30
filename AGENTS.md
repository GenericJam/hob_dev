# hob_dev: agent instructions

You're in **hob_dev**, the development tools for hob, a desktop UI framework for Elixir drawn with
GPUI. Read this before changing anything.

**Most of the library isn't here yet.** The packagers in `lib/hob_dev/release/` are the first part;
their pages in `docs/` say what has never run on the system it is for. `HobDev.Host` and `HobDev.Push`
send modules to a running VM, over loopback only. The rest arrives when
`apps/gpui_dev` is imported from the GPUI fork (step 2 of the
[roadmap](https://github.com/GenericJam/hob/issues/1)). Don't add modules, tasks or stubs to stand in
for it. The README describes the goal; its Status section says what exists.

## Three repositories

Know which one to edit before you change anything.

| Repo | What lives here | Edit when |
| --- | --- | --- |
| **hob** | The runtime library: windows, drawing, events, menus, the Rust code, and the inspector that runs inside the app | An app behaves or looks wrong, or needs something in order to start |
| **hob_dev** | Development tools: MCP server, dashboard, smoke flows, monkey testing, recorder, coverage; later, pushing to other machines | Launching, driving, inspecting or testing an app from outside it |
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
- **`HobDev.Host` listens on loopback only.** Don't add a way around that before the question in
  `decisions/2026-12-30-pushing-to-other-machines.md` is answered.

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
