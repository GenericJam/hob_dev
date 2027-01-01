# Your change on another machine

You edit on one machine and run one command. The app that runs on the Windows machine beside you has the
change, and is still where it was: the same windows, the same text typed in.

**Tried on one Linux machine only so far**, between two folders. Not on Windows or macOS, and not between two
machines.

## Once for each machine

The other machine, the *target*, needs a checkout of your app, built there: `mix deps.get`, `mix compile`,
native library included. Both need the same OTP release and the same minor version of Elixir, and `hob_dev`
in `mix.exs`. Then, in a terminal on the target's desktop, in the app's folder:

```
$ mix hob.host --network --pair
The app is running, and changes are taken on 192.168.1.20, for machines on this network.

On the other machine, in a project with hob_dev, type this:

    mix hob.pair 192.168.1.20 lunch-phone-glass
```

On your machine, type that line. (The shell remembers the words, and other users of your machine can see them
while it runs. They are worth nothing once it has paired, or after five minutes.) The target
is called after its system, or as you like with `--name`:

```
$ mix hob.pair 192.168.1.20 lunch-phone-glass
Paired. This target is called windows.
```

The terminal has to be one on the desktop. A program started over SSH generally can't open a window there.

## From then on

On the target start the app with `mix hob.host --network`. On your machine, after an edit:

```
$ mix hob.push
windows  loaded Notes.Window
macos    nothing to send: it runs what is here
```

(`mix hob.push windows` sends to that one only.) Windows are drawn again at once. The exit status is 0 only if
every target runs each module as it is here, and has the dependencies they need.

**A push is in the memory of the running app only.** Start the app there again and it is the one that is
built there. The next push sends what differs. So update the checkout there now and then.

**Closing the app's last window doesn't end it there,** nor does its Quit. The next push that changes something
opens its first windows again, so you needn't walk over. It does so too if the app is one that stays without a
window, as with an icon in the tray. This needs the hob after 0.1.0-rc.2 and an app of `Hob.Windows`. An app
that calls `System.stop/1` itself still ends, and `mix hob.host` with it.

## What is sent, and what isn't

The modules of your app, and of its dependencies given as a `path:`. Not sent, so update the project on the
target, build it and start it again:

- **Native code.** A module that calls it keeps its old version, and the push says so. If hob's own native
  library differs, nothing is sent.
- **Other dependencies.** If one is another version there, or missing, the push names it and doesn't count as
  complete. If one is missing there though `mix.exs` is the same, it is named and the push is complete: it may
  be for another system only. After a change to `mix.exs` the target needs a build of its own.
- **Files in `priv`, and configuration.** The push doesn't notice these.
- **The list of what your app starts.** A new process in the supervision tree starts when the app does.

A module that is only in the build there stays, and is named. One that is only here is sent.

Your machine compiles for every target. So **ask for the system while the app runs, not while it is
compiled**: `if match?({:win32, _}, :os.type())` in a function, not around it. The other way, Windows
would get what was compiled for Linux, and nothing would say so. The same goes for `__DIR__`, `Mix.env()`,
`Application.compile_env`, and for `System.get_env` outside a function.

## What a paired machine can do

**Everything you can do on the target**: it sends code, and the target runs it, as you. So pair only machines
of your own, and end `mix hob.host` when you don't need it. The other way round a target can't run
anything on your machine.

- `mix hob.host` listens on your network only with `--network` or `--address`, for that start only. Without
  them, only programs on the same machine reach it.
- The three words let one machine in, once. They end after five wrong tries or five minutes. Read them out or
  type them; don't put them in a chat.
- If the right words are refused twice, stop: another machine may be answering in the target's place. Use
  another network.
- `mix hob.host --forget NAME` on the target takes the trust back, at once. `mix hob.pair` lists your
  targets, and `mix hob.pair --forget NAME` removes one from your list.

Others on the network can see that the target listens, and can keep you from reaching it. They can't push.
[The decision](https://github.com/GenericJam/hob_dev/blob/main/decisions/2026-12-30-three-words-pair-two-machines.md)
says how, and what was considered.

## When it doesn't work

- *Can't be reached:* is `mix hob.host` running with `--network`, and does the target's firewall let it in?
  Windows may ask when it first listens. It uses port 4051.
- *Several addresses*, as with a VPN: `mix hob.host` lists them. Take the one that both machines share.
- *The address has changed:* pair again. The target keeps its name.
- *A process still runs the version before:* the push would end it, so it is refused. End that process or start
  the app again.
