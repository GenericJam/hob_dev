# Pushing code to other machines

- Date: 2026-12-30
- Status: accepted, and superseded in part by `2026-12-30-three-words-pair-two-machines.md`. Kevin chose
  the first of the three choices in "The open question", with a code that is easy to type. That record says
  how a target listens, how two machines pair, and what a stranger can do. What this one says about those
  is how it was before. `2026-12-31-a-push-goes-into-the-apps-own-build.md` replaces which modules a push may
  replace and what counts as changed, and has the Mix tasks. The rest holds: keys and trust once paired,
  versions, pushes, atoms and limits.
- Roadmap: [step 5](https://github.com/GenericJam/hob/issues/1), one machine for three systems

## Context

A hob app has to be seen on Linux, Windows and macOS, and is edited on one of them. The app runs on
each system itself: hob has no remote displays
([decision](https://github.com/GenericJam/hob/blob/main/decisions/2026-12-30-no-remote-displays.md)).
So the changed code has to get to the other machines, and logs, screenshots and the inspector back.

Compiled Elixir modules are the same on every system. Code that arrives in a running VM can replace
the old version there, and processes go on with their state.

A program that does this runs whatever it is sent. Everything below follows from that.

What was looked at first:

- **`mob_dev`** pushes modules to a phone over Erlang distribution, through a cable or simulator. Taken
  over from it: a changed module that calls native code isn't reloaded, because a VM can't swap it
  safely; after a push, the target's `module_info(:md5)` is compared with the local one; the version of
  Elixir is checked because a mismatch once cost hours; a tool stops only processes it started.
- **`mob_pair`** pairs two apps with a QR code, or with a code of eight characters that a person types
  (SRP-6a). The host asks its user to allow it. Between two phones it then uses TLS 1.3 with both
  certificates pinned. A code lasts five minutes and five wrong tries, and at most eight callers that
  haven't shown who they are, two from one address, are let in at a time. (From its README and
  DECISIONS.md.)
- **The inspector in the GPUI fork** listens on `127.0.0.1` only, and wants a random token from a file
  that only its user can read.

## What exists

In `HobDev.Host` (the target), `HobDev.Push` (the development machine) and the modules under them.
Tested on Linux, over loopback, with two BEAMs. Not tried on Windows or macOS.

**The host listens on loopback and has no way to do anything else.** It refuses every address but
`127.x.x.x` and `::1`, whatever its options say. That stays until the open question is answered.

**It loads modules into the VM it runs in.** Starting the app in a VM of its own comes later (see
"Planned"). There is no Mix task: the functions are called from Elixir.

### Who may push

- Each side has an Ed25519 key in a certificate it signed itself, and is known by the certificate's
  SHA-256. Connections are TLS 1.3 only, and each side checks the other's certificate against the
  fingerprint it has. A key the host doesn't know is refused by TLS, before the host's own code reads
  anything from it, unless a pairing is open. Session resumption is off, because a resumed session shows
  no certificate.
- In TLS 1.3 a client is connected before the server has looked at its certificate. So `HobDev.Push`
  sends no module until the host has answered its first message.
- The host opens a pairing when its caller asks, and returns a code with its address, its fingerprint
  and a secret of 128 random bits. The development machine checks the fingerprint first, and then
  sends an HMAC-SHA256 made with the secret, over both fingerprints. The host compares it, in constant
  time, with the one for the key it saw in the handshake.
- A pairing takes one machine and ends with it, after five wrong proofs, or after five minutes. The
  host handles proofs one at a time, so two that arrive together can't both win.
- The key is in a file, and each trusted machine is a small file of its own, named after its fingerprint.
  They are made readable by their owner only from the first moment, and put in place whole. The host keeps
  no copy of the list: it looks at the files for every connection and every request. So a machine that is
  forgotten is refused at once, also on an open connection, and by every host that uses the directory.
- The host doesn't start if its key is damaged, as a new one would make it a stranger to every machine. It
  doesn't start either if others can read the key or write to the directory, or if everyone can write to one
  it is in that has no sticky bit. A group that can write to one of those isn't noticed. On Windows who can
  read or write them isn't checked, and the files take the access list of their directory.
- The key and the pairing's secret are kept in a form that no log format prints, as a crash writes down the
  state it happened in.

### What someone who isn't trusted can do

- Open a connection. The host has 16 sockets at most besides the one it listens on. One is closed after
  ten seconds if it hasn't shown a trusted key and compatible versions by then, also when the caller
  reads nothing of what it is sent. The time doesn't count while the host decides on a pairing. A caller that was
  turned away has one second to hang up. So a program on the same machine can keep others out by
  coming back for all 16, for as long as it goes on, but it can't use up the VM's sockets.
- Send a TLS handshake, in which no message may be larger than 16 KiB. What a whole handshake can take was
  not measured. A connection with 16 KB of an unfinished one took about 77 KiB of the host's memory.
- While a pairing is open: send one message of at most 128 bytes, asking to be paired. Five wrong ones
  end the pairing.

### A push

- One message holds all of it, 64 MiB and 10,000 modules at most. The largest build found on the
  development machine had 48 MiB, its development tools included. A message that is cut off or changed
  on the way is never acted on.
- Versions are compared before anything else. Another OTP release, another minor version of Elixir or
  another native library is refused with a text that names both and says what to do. The host decides,
  and takes nothing on that connection. Another version of the protocol is recognised by the header of
  every message.
- The host checks the whole push before it changes anything: each SHA-256, that each module has the name
  it was sent under, that it replaces only modules an earlier push brought, that no process is still in
  the version before the current one, and that the VM accepts all of them. If anything is wrong, nothing
  is loaded, and the answer lists what.
- All modules then change in one step (`:code.finish_loading/1`).
- Two kinds stay out of that step. A loaded module that calls `:erlang.load_nif/2` keeps its old version.
  A module with an `@on_load` function is loaded after the others, and may fail. In both cases the
  development machine gets an error that names them, and what was loaded.
- A push names the modules it was made for, by a hash of their list. If another push came in between, the
  host refuses it and changes nothing. Otherwise two machines, or two terminals, could leave a mixture that
  neither of them built.
- If the connection is lost before the answer, the development machine is told that the result isn't
  known. The next push compares again and sends what is missing.
- Pushed modules are in the VM's memory only, and so is the list of them. Both stay when the host stops and
  is started again in the same VM, and are gone when the VM stops. The next push then sends all.

**What the hashes protect against, and what not.** The VM believes what it loads. Erlang has no check that
a module's code is sound. While this was being tested, modules with one changed byte and a matching hash
ended the receiving VM, or made it take memory without limit: 51 GB, twice, which took the whole desktop
down. So no byte of a push reaches the VM's loader before the SHA-256 of every module in it is right. That
protects against damage on the way and against tampering, and against nothing else. A machine that is
trusted can still take the host down, by mistake or on purpose, and more than that, as it can run any code.
No test may load a damaged module; the tests check that one is refused before that.

**Atoms.** The VM never frees one, and stops when its table is full. Reading a message makes none; module
names stay text. Loading makes atoms of the names in a module, as it has to. The host counts them first,
each name once: those in the modules' tables, in their literals, and in what `module_info/1` returns. It
refuses a push that could fill more than nine tenths of the VM's table. What isn't covered: atoms that a
module's code makes when it runs, as `String.to_atom/1` does. Modules compiled by OTP 27 or earlier are
refused, because they keep these names in another form.

**What counts as changed.** A hash of the module without four parts: the syntax tree, the
documentation, notes for the compiler, and names of private functions. The VM doesn't read any of
them: a test loads a module without them and sees no difference. What a program can see through
`module_info/1` counts, also the compiler options and the path of the source. So building in another
directory sends everything once.

### Limits

- **Protocols.** An app's implementation of a protocol isn't found in a VM where that protocol is
  already consolidated, as it is under Mix. The VM the app runs in has to be started without
  consolidation.
- **A process that never leaves old code** stops the third push of its module, with an explanation. The
  other way, killing it, is what `:code.load_binary/3` does, and would lose its state without a word.
- **An `@on_load` function that never returns** blocks the host, and no other push gets through.
- **The certificates' dates aren't used**, so that a wrong clock on one machine doesn't matter.

## Why TLS with pinned keys

| | What it needs | Why not |
| --- | --- | --- |
| Erlang distribution over TLS | A certificate setup, and a node name service on a port of its own unless replaced | Whoever is connected can call anything in the VM. There is no message to refuse, no size limit, and names from the other side become atoms |
| SSH alone | An SSH server on every target. On Windows it is an optional feature that an administrator has to install | A program started over SSH generally can't open a window the user sees: it isn't in their desktop session. A host program is needed all the same |
| **TLS 1.3 with pinned keys, and messages of our own** | Only what OTP has (`:ssl`, `:crypto`, `:public_key`) | Two small things are ours to maintain: the messages and the list of keys |

That SSH sessions can't open visible windows is common knowledge about Windows and macOS and wasn't
tried for this record. A host in the user's session can also be reached through an SSH tunnel; see the
second choice below.

## The open question

**How does a target decide whom to trust, once the two are on different machines?** What exists works
with each of these. They differ in who listens to the network, and in what you do once per target.

In all of them the host program has to be started in the desktop session of the target, and a machine that
is trusted can run anything there as that user, or take the host down. The question is only who gets that
far. What is said about Windows and macOS below is general knowledge and wasn't tried.

### 1. A pairing code, and the target listens

The host listens on the target's network address, when started with an option that says so. It shows a
code; you enter it on the development machine, once per target.

- *Windows:* the firewall asks when the host first listens, and an administrator has to allow it.
  *macOS:* it asks if its firewall is on. *Linux:* one firewall rule, if there is a firewall.
- The code is 126 characters, to be copied and pasted between machines. For typing, `mob_pair`'s eight
  characters and its SRP-6a could be taken over.
- *Someone on the same network* sees that a host is there, can hold its 16 connections and so delay a push,
  and can spoil a pairing that is open. They can't push. If there is a mistake in the code that runs
  before a key is trusted, theirs is a machine that runs what it is sent.
- To build: the option, a limit of connections per address as `mob_pair` has, the question to the person at
  the target whether to allow it, and the short code if wanted.

### 2. SSH, and the target listens on loopback for good

The development machine opens an SSH tunnel to the target. Whoever can log in there can reach the host, and
is then paired with a code as now. Whoever can log in as the user the host runs as needs no code: the files
that say who is trusted are theirs to change.

- *Windows:* an administrator installs and starts the OpenSSH server, and adds your key. For an
  administrator's account the key goes in a separate file with its own permissions. *macOS:* turn on
  Remote Login. *Linux:* often there already.
- *Someone on the same network* reaches the SSH server and nothing of ours. They can try passwords, if
  it takes passwords. Your key opens a whole shell there, not only pushes.
- To build: nothing for the connection. hob_dev could open the tunnel and carry the pairing code itself.

### 3. A pairing code, and the target calls

The development machine listens, and shows the code. You enter it on the target, which then calls
whenever its host program runs. It listens to nobody.

- *Windows, macOS and Linux as targets:* no firewall change, and no administrator. The development
  machine needs one, once. This also reaches a virtual machine behind its host's network.
- *Someone on the same network* finds nothing on the targets. They can reach the development machine,
  where a stranger can't run code even if the check of keys had a mistake, but could pose as a target and
  be sent the app.
- To build: the most. Calls the other way round, calling again after sleep, and a process on the
  development machine that is always there. The planned `mix hob.server` is one.

### Recommendation

**The first, with listening off unless asked for at each start.** It is what `mob_pair` does, works the
same way on three systems, and asks least of someone new. The second needs nothing more from this
repository, so it stays possible for people who have SSH set up, and is the better one on a network you
don't trust. The third is the safest for the targets; it is worth its price if the Windows firewall turns
out to be a real obstacle.

## Planned

None of this exists.

- **The answer to the question above**, and listening beyond loopback if the answer needs it.
- **The app in a VM of its own**, started by the host and controlled through its standard input and
  output, as the tests here do with OTP's `:peer`. Then an app that crashes, or a module that ends the VM,
  leaves the host running, and restarting the app is how native code and stuck processes are dealt with.
  That VM needs a limit on its memory, set by the operating system. The host stops only what it started.
- **`priv` files and configuration.** Paths need the care that module names got: nothing absolute, no
  `..`, no links out of the directory. Configuration is read on the development machine, as `mob_dev` does,
  so `System.get_env/1` in `runtime.exs` sees that machine's environment.
- **Logs, screenshots and the inspector.** The inspector stays on the target's loopback with its token. The
  host passes its commands on over the connection it has.
- **Mix tasks**: `mix hob.push`, `mix hob.connect`, and one to start the host.

**What always has to be built on the target:** the Rust library, every dependency with native code, and
Erlang and Elixir themselves in matching versions. Pushing modules doesn't replace that.

**One smoke flow on three systems** would then be: the same flow file goes to each target's inspector
through its host; screenshots are compared with that system's own pictures; and a target that fails,
can't be reached or was skipped makes the whole run fail.

## Consequences

- Nothing has to be installed for the transport on any system beyond Erlang.
- The messages, the pairing and the list of keys are ours to get right and to keep right. They are the
  part to review first when anything here changes.
- A change to a message needs a new protocol version in `HobDev.Push.Protocol`.
- When the question is answered, a new record says so and this one gets its final status. Until then,
  don't add a way to listen on another address.
