# A push goes into the app's own build

- Date: 2026-12-31
- Status: accepted
- Adds to `2026-12-30-pushing-to-other-machines.md` and replaces two things it says: that a push only
  replaces what a push brought, and that the path of the source counts as a change.

## Context

Until now a push brought modules into a VM that had none of the app's. A target really runs the app from a
checkout of its own, built there, because native code has to be. So the modules are there already, from
files, and the commands (`mix hob.host`, `mix hob.pair`, `mix hob.push`) have to start from that.

What is called *tried* below was run with Elixir 1.20.1 and OTP 29 on Linux.

## Decision

### Which modules may be replaced

Those whose file is in the app's own `ebin` directory, or in that of a dependency given as a path, and those a
push brought. The host is told the directories when it starts and compares where the VM has each module
from. So Erlang, Elixir, hob_dev, `:ssl` and every dependency from Hex or git are refused, also if a
trusted machine sends a module with such a name. hob_dev is left out even where it is given as a path.

This guards against mistakes. A trusted machine can run any code, so it isn't a barrier for one.

Dependencies from Hex or git aren't sent. Many have native code or are compiled for the system, and `mix.lock`
already says which they are. The development machine sends a hash of each one's entry, and the target names
those that differ.

### When two builds of a module are the same

The content hash leaves out `CInf`, the compiler's notes, with four chunks that the VM never reads. Tried with
160 modules built in two folders: only `CInf` differed, which holds the source's whole path, and one module
that uses `__ENV__.file`. That one really is another module, and is still sent.

What is called the same now though it isn't quite: two builds of the same code with another compiler
version or other options, if these changed nothing in the code. Only `module_info(:compile)` shows it.
Rewriting the path instead would have needed the project's folder on both sides, for Erlang's options too.

### Modules that aren't loaded yet

Mix's VM loads a module at its first call, from the file as it is then. Someone may have compiled in between.
So the host loads all modules of the app when it starts, before the app does, and compares what the VM has with
the file. What it reports is then what runs. One whose `@on_load` fails stays out and counts as different: the
next push sends it, and says why it isn't loaded.

### Protocols

Mix consolidates protocols: their implementations become a fixed list. Tried: an implementation that comes
later isn't used, and with a fallback to `Any` nothing says so. `--no-protocol-consolidation` doesn't help, as
Mix still uses the folder an earlier compilation left. So `mix hob.host` takes that folder off the path after
compiling and unloads those protocols, and the ordinary ones are loaded in their place. The files stay for
`mix run`. The app is slower by that lookup, and is otherwise the one that starts by itself.

### What is only on one side

- **Only here:** sent, if the target's build has its app. A path dependency that the target doesn't have isn't
  sent, and is always named. If `mix.exs` is the same on both, that is a note: as a rule it is for one system,
  environment or variable only. If `mix.exs` differs, the push isn't complete: after a change to it the target
  needs a build of its own anyway.
- **A dependency only there:** a note, because the modules from here don't need it.
- *Tried and dropped:* finding out from the text of `mix.exs` and `mix.lock` which ones are for another system.
  It also hid dependencies that were for tests or behind a variable, and the app there then failed. A line too
  many is better than a missing one.
- **Only there, brought by a push:** deleted.
- **Only there, in its build:** left, and named. Deleting it would do nothing, because the VM loads the file
  again at the next call. It may also be one for that system.

### Older and newer checkouts

It doesn't matter for modules: what differs is sent. What a push can't bring is named and makes the exit
status 1, though the modules are loaded. The app's name has to be the same, or nothing is sent.

After a restart the target runs its own build. `mix hob.push` says so whenever it has sent something, and
`mix hob.host` when it receives it. Writing the modules to the target's `_build` was not done: Mix there would
find files its records don't know, and the next compilation would be anyone's guess.

### Keys and names

One key per user on the development machine, and the targets belong to the user too, not to a project. A
pairing is between two machines. Per project, the words would have to be typed again for each app, for the same
trust. What could go wrong, a push into another app that happens to run there, is refused by the app's name.

The key of a machine as a target and its key as a development machine are two, so losing or resetting one
leaves the other. They are in the user's data folder (`~/.local/share/hob_dev`, `%LOCALAPPDATA%\hob_dev`), not
the cache.

A target is called after its system unless told otherwise. The system comes as a number with the host's proof,
and is used only once that is right.

### Drawing again

After a push `mix hob.host` has every `Hob.Runtime` render its windows, as hob's own reload does. Otherwise a
change would show at the next click. Code that fails while drawing is shown in the target's terminal, and
`mix hob.push` doesn't know of it: it reports what is loaded.

## Consequences

- Protocol version 3.
- **What a module asks while it is compiled is answered by the development machine.** `:os.type()` around a
  function gives Windows what was compiled on Linux, without a word. The page for authors says so. It can't be
  told from a change: the module is another one either way.
- The host ends with the app and the other way round only through the VM. An error in the host is said, and the
  app goes on.
- A target's address is kept as it was when pairing. If it changes, pair again.
- A reviewer ran it with a real window and hob's real native library, on Linux with a display in memory.
  Not checked: Windows and macOS, two real machines, and a push that a changed native library stops.
- `priv`, configuration, logs, screenshots and the app in a VM of its own are still as planned in the older
  record. So is finding targets by themselves.
