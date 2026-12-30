# Security policy

## Reporting a vulnerability

Report it privately on GitHub with
[**Report a vulnerability**](https://github.com/GenericJam/hob_dev/security/advisories/new)
(the repository's Security tab), or email **genericjam@gmail.com** with
`[hob_dev security]` in the subject. Please don't open a public issue, pull
request or discussion for a vulnerability.

Include what you can of:

- the hob_dev version (or commit), your OS, and the Mix task or component
  involved;
- what the attacker controls: a web page, a network peer, a flow or trace file,
  a file name;
- steps or a proof of concept that reproduce it;
- what it lets the attacker do.

The same address covers `hob` and `hob_new`. If a problem spans several of them,
send one report and I'll coordinate the fixes.

## What happens next

- I acknowledge reports within 7 days.
- I confirm or rule out the issue, then fix it.
- Once the fix is published, I publish a GitHub security advisory that credits
  you, unless you'd rather not be named.
- Please keep the details private until the fix is released, or for 90 days
  after your report, whichever comes first. If a fix needs longer, I'll tell you
  why and we'll agree on a date.

## Supported versions

hob_dev has no release and no library code yet. Until the first release, fixes go
to the `main` branch. After it, while hob_dev is pre-1.0, they go into the next
release only, and older versions don't get backports.

The tools it will inherit are in
[GenericJam/gpui](https://github.com/GenericJam/gpui/tree/carascan/apps/gpui_dev)
for now. Report problems in them to the same email address.

## Scope

hob_dev is meant to run on a developer's machine with their permissions, start
apps, drive them, and later push code to other machines. This is the scope for
those tools as they arrive.

**In scope:**

- **The development server and dashboard:** access without the token, listeners
  bound more widely than intended, and requests that a web page in the
  developer's browser can make to them.
- **Pushing code to a target,** once it exists: a host program that accepts code
  or commands from someone it shouldn't, and leaked or predictable credentials.
- **Data that comes from an app, a target or a recorded file:** unsafe handling
  in the dashboard, trace viewer or flow runner.
- **Secrets** exposed through logs, traces, generated files or file permissions.
- **Command or path injection,** when the attacker controls the value without
  already controlling the project.
- **Development access that reaches a released app** because of hob_dev.

**Not vulnerabilities on their own:**

- The project's `mix.exs`, build scripts or dependencies running code on your
  machine. Mix trusts them by design.
- An authenticated client launching programs, evaluating code or driving an app.
  That access is the point of the tools.
- Bugs in Erlang/OTP, Elixir, the operating system or a third-party library.
  Report those upstream. Do tell me if hob_dev needs to move to a fixed version.
