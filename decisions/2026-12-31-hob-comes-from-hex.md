# hob comes from Hex, and hob_dev is published from its tag

- Date: 2026-12-31
- Status: accepted
- Supersedes: the git dependency in `2026-12-30-the-development-server-moves-here.md`; the rest of that
  record stands.

## Context

hob 0.1.0-rc.1 is on Hex. Hex takes no package that has a git dependency.

## Decision

- **`{:hob, "~> 0.1.0-rc.1"}` instead of a commit.** `mix.lock` pins the version for this repository, so a
  new hob still can't break CI here without a change here. `HOB_CHECKOUT` works as before.
- **The workflow publishes only from the tag `v<version>`.** The documentation links to the source under
  that tag, so package, links and code are the same state.
- **It is started by hand**, not by a push as in mob: Hex holds a new package until an owner approves it,
  so somebody has to be there.
- **The job that builds and publishes can't write to the repository.** It runs the code of every
  dependency. A second job, which runs none, makes the GitHub release.

## Consequences

- A change that needs a new hob waits until that hob is on Hex.
- An app that takes hob from Hex no longer needs `override: true`; one that takes it from a folder or from
  git still does.
- hob 0.1.x versions that change the inspector can meet an older hob_dev. The inspector describes its own
  commands to the server, which softens this.
