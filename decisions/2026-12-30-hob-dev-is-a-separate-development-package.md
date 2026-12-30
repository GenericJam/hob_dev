# hob_dev is a separate, development-only package

- Date: 2026-12-30
- Status: accepted

## Context

hob needs tools that a finished app has no use for: an MCP server and dashboard, smoke flows, a
monkey tester, a recorder, and later a way to push code to other machines. They bring a web
framework with them, and some of them run code on request. Neither belongs in an app that people
install.

mob splits the same way, into `mob` and `mob_dev`, and hob does what mob does when in doubt. The
GPUI fork hob starts from already has its tools in a package of their own, `gpui_dev`.

rext, the project hob replaces, had the split too, and got it wrong in one place. Opening an app's
windows is `Rext.boot/1`, and the only thing that called it for a generated app was
`RextDev.Boot.run/0`, which lives in `rext_dev` and is evaluated by `mix rext.run`. The generated
project had `rext_dev` as `only: :dev`, and its own `Application.start/2` started an empty
supervisor. Everything worked in development. A released app started and opened no windows.

## Decision

`hob_dev` is its own repository and package. An app depends on it with
`only: :dev, runtime: false`.

The rule: **an app must start and run without `hob_dev`.**

- Whatever an app needs to start, open its windows and keep running lives in `hob`.
- `hob_dev` may depend on `hob`. `hob` never depends on `hob_dev`, calls it, or checks whether it is
  loaded in order to do its job.
- The part of the inspector that runs inside the app stays in `hob`. What launches, connects to and
  drives the app lives here.
- A tool here starts an app the way the app starts by itself. It may add environment variables or
  arguments, but not a step that opening the windows depends on.

## Consequences

- An installed app carries none of these tools or their dependencies.
- Running from source with `hob_dev` present can't show that the rule holds. A generated app has to
  be built as a release, without `hob_dev`, and seen to open its window. That check belongs with the
  generator and the release task (step 6 of the
  [roadmap](https://github.com/GenericJam/gpui/issues/150)); it doesn't exist yet.
- A change to the inspector often touches two repositories, `hob` and `hob_dev`, and their versions
  have to be kept in step.
- Developing on one machine for three systems (step 5 of the roadmap) has a place to live that no
  user of an app ever receives.
