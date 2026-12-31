# The development server moves here, with hob as a pinned git dependency

- Date: 2026-12-30
- Status: accepted; the git dependency is superseded by 2026-12-31-hob-comes-from-hex.md

## Context

The MCP server, dashboard, smoke flows, monkey tester and recorder were `apps/hob_dev` in hob's umbrella,
and `apps/gpui_dev` before the rename. They belong in this repository
(`2026-12-30-hob-dev-is-a-separate-development-package.md`). They use hob's inspector client, traces and
flows, so this repository now depends on hob, and hob isn't on Hex.

## Decision

- **The history came along.** The commits that touched either path were rewritten with git filter-repo so
  that the files sit at the root, and merged as an unrelated history. Authors, dates and messages are
  untouched, so a number such as #96 in them is an issue of GenericJam/gpui, although GitHub links it to
  this repository.
- **It is merged with a merge commit.** A squash or a rebase would lose the imported history.
- **The modules keep their names**, `Hob.DevServer.*`, next to `HobDev.*` for what was written here. The
  import could then be compared with its source byte for byte. Renaming them is a change of its own.
- **`hob` is a git dependency on one commit**, with `sparse: "apps/hob"`. A branch would let a push to hob
  break this repository's CI without a change here. hob's `mix.exs` notices that it is outside its
  umbrella and needed no change.
- **`HOB_CHECKOUT` replaces it with a local checkout**, for work on both. The end-to-end tests use the same
  variable, so the tools and the app they drive come from the same hob.
- **The end-to-end tests moved too**, and aren't part of CI. They need hob's Rust library, which takes long
  to build, and in hob they weren't part of `mix ci` either. AGENTS.md says how to run them.

## Consequences

- Until hob deletes its `apps/hob_dev`, there are two copies. Changes go into this one.
- After that, hob's CI no longer sees a change to the inspector that breaks these tools. It shows here,
  when the pinned commit moves.
- hob's Credo limits complexity and nesting; this repository's `.credo.exs` lists its checks and has
  neither. Three functions here and one in a test script are over hob's limits, as they were there.
- An app chooses the hob it runs with (`override: true`), so hob_dev can meet a hob it wasn't tested with.
  The inspector describes its own commands to the server, which softens this but doesn't remove it.
- hob_dev can't be published on Hex before hob is: `mix hex.build` refuses a git dependency.
