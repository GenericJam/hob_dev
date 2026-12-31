# Three words pair two machines on one network

- Date: 2026-12-30
- Status: accepted
- Answers the open question in `2026-12-30-pushing-to-other-machines.md`: how a target decides whom to
  trust, once the two are on different machines. What that record says about pairing, listening and
  strangers is replaced by this one. The rest of it holds.

## Context

The target runs the code it is sent. A machine that is trusted can run anything there as the user the host
runs as, and can take the host down. So everything here is about who gets that far.

The first version worked on one machine only and had a pairing code of 126 characters, to be copied.

**Decided by Kevin:**

- The code has to be easy to type. Something like three combined words is enough.
- The two machines are on the same network.

**Chosen from that by the hob_dev agents**, and written on
[issue 5](https://github.com/GenericJam/hob_dev/issues/5) for him to object to: everything below.

## Decision

### The target listens, on a private address, when asked to

- Loopback stays the default. For other machines the caller names an address at each start, or says
  `:network` if the machine has only one that fits. Nothing remembers it.
- It has to be a private address, and one this machine has: 10/8, 172.16/12, 192.168/16, 169.254/16, or
  fc00::/7 for IPv6. A public address or "all addresses" is an error, in the code and not only by default.
  What the system bound is compared with what was asked.
- **100.64/10 has to be named.** Tailscale uses it, and so do internet providers, for many customers behind
  one public address (RFC 6598). There the other machines are strangers, and a program can't tell which it
  is. So `:network` never takes such an address, and only a host that listens on one serves callers from
  there. Whoever names one has to know that it is the VPN's.
- IPv6's link-local addresses (fe80::) are left out. They are only complete with the number of a network
  interface, which is another one on each machine.
- If several fit, as with a VPN or with containers, they are named and one has to be chosen. Picking
  one could mean listening on a network nobody thought of.

### Three words

- The target shows three words, `ivory-tunnel-goat`. A person types them on the development machine, with
  the target's address. Case, spaces and hyphens don't matter.
- They come from a list of 400, chosen from BIP-39's English words (MIT; the notice is in the file). No
  two begin with the same three letters, and no two differ in only one letter or one sound. The sounds were
  compared once, with CMU's pronouncing dictionary, which is American English. Unpleasant words are left out.
- That is 64,000,000 combinations, each as likely as any other. With five tries a stranger has one chance in
  12,800,000 for each pairing that is opened.
- **On one machine this is weaker than the code it replaces.** That one had 128 random bits and the target's
  fingerprint, so a false target on loopback was found out before the client said anything. Now another
  user of the machine who answers on that port gets one guess for each attempt, and the label. It is
  the price of having one way to pair. Machines that are paired are as safe as before.
- **No program may open a pairing by itself** after one failed or ran out: each gives strangers five more
  tries. A person at the target asks for it.
- A word that isn't in the list is named before anything is sent, and costs no try.

### SRP-6a, because three words can be guessed

64,000,000 is nothing for a computer that can check guesses by itself. Trying them all against a hash
of the words would take one core of the development machine about four and a half hours, and many cores
minutes. The machines don't know each other's keys yet either, so whoever answers may be anyone.

With SRP-6a (RFC 5054) both sides show that they have the words, and neither sends anything a guess could be
checked against. It follows `MobPair.Srp` of mob_pair, copied and not depended on. OTP's `:crypto` does the
arithmetic, in the RFC's group of 2048 bits.

1. The client sends its value A.
2. The host sends a salt and its value B.
3. The client sends a proof, and the name it wants to be listed under.
4. The host compares, trusts the client's key if the proof is right, and answers with a proof of its own.
5. The client trusts the host's key only if that proof is right. Until then it has talked to an unknown
   machine and told it nothing but that name.

Both proofs are made over the certificates of both sides as each saw them. Someone in the middle has to
show certificates of their own, so a proof they pass on is wrong. A and B are new each time, so an old
proof is too. Values of 0 mod N are refused, as the key would be known with them.

- **A try counts when the host compares a proof,** before it answers. What it sent up to then depends
  on the words in no way that helps a guess: 2 makes every number in the group, so every guess fits the B
  that was seen. A caller that breaks off earlier has learned nothing and uses up no try.
- Five wrong proofs, five minutes or one machine end a pairing, as before. An exchange that began with
  words shown earlier is refused and doesn't count.
- **A false target gets one guess for each time a person tries to pair with it.** It has to choose the guess
  before it sees the proof, and can't check a second one afterwards. This is what SRP-6a promises, and
  the tests show it for one case.
- **Nothing limits how many such guesses there are.** Someone in the middle has the five tries at the target
  and one more for each attempt of the person: after n attempts (5 + n) in 64,000,000 for that pairing, so 1
  in 2,560,000 after twenty. The real target doesn't see these attempts. The person can't tell either: a
  false target answers "wrong words", as if they had mistyped. So:
  - If words that were typed correctly are refused twice, stop. Suspect the network and use another.
  - No program may repeat a pairing by itself. Each attempt needs a person who types the words. This holds
    for the Mix task that is to come.
- **A refusal is a number, not text.** Whoever answers hasn't proved anything yet, and text of theirs in a
  terminal could clear it or tell the person what to do. The client turns the number into one of six reasons.
- **A pairing can succeed at the target only.** If the connection ends right after the host compared the
  proof, the host trusts the client and the client doesn't know it. A gap of several seconds in the network
  can do that, which is why the host gives an accepted machine ten seconds and not one. Someone in the middle
  can cause it too and gains nothing by it, as the key is the client's. New words pair the
  two; `HobDev.Host.forget/2` undoes it.
- **No question to allow the machine,** unlike mob_pair. There a code may be on screen for whoever looks at
  it. Here someone at the target opens a pairing and passes the words on: that is the consent.

## A hostile machine on the same network

What the first version could leave open, because only programs on the same machine could call it, looked at
again:

- **It can see that a host is there,** and tell from its certificate that it is hob_dev and which one. The
  certificate is shown to every caller.
- **Places.** 16 sockets at most, now with four at most for one address, so one machine can't hold them
  all. A machine that takes four addresses can, and on a network that is easy. Then nobody gets in, for as
  long as it goes on. The clock of ten seconds makes it come back for each place, no more, and a caller that
  was refused has one second to hang up.
- **IPv6 places are counted by /64,** as one machine can take any number of addresses in its own. The price:
  all machines of that network share four places, so one of them can keep its neighbours out with four
  connections. It could before with sixteen. Machines of other networks still get in.
- **The same address is no proof of being the same machine.** Whoever takes a trusted machine's address can
  use up its four places. Everything that matters is decided by keys.
- **It can spoil every pairing** by sending five wrong proofs, or by standing in the middle. The person sees
  that it failed and has to try again, or do without that network.
- **Work.** A caller costs a TLS handshake and up to about 77 KiB. While a pairing is open it can also start
  an exchange, one for each connection, which costs a few ms for SRP: 0.7 to 4 ms were measured on an
  i9-12900HK, more when it was busy. It can end there, so it uses up no try and the pairing stays open. A
  first value that can't be right is refused before that work. Only the places and the clock bound this.
  Four callers from one address that connected again and again got 575 exchanges a second and kept about
  three cores busy, in a VM that had four. Without a pairing open the handshakes alone did the same. It is
  the VM the app runs in, so such a machine can make the app slow.
- **The log.** `:ssl` wrote a notice for each failed handshake, so anyone could have filled a disk. Only
  errors are written now, which a stranger's bytes don't cause. It also means that the host keeps no record
  of who tried.
- **Another program on Windows** could once listen on the same port and take the callers. The host asks for
  the port alone (`exclusiveaddruse`). That is from OTP's documentation and wasn't tried.
- **Callers from outside the private ranges** are hung up on before TLS. That keeps the internet out unless
  something passes it on under a private address: a router set up to forward the port, a proxy, a VPN
  gateway. It is a second line. The first is that nothing gets in without the words or a trusted key.
- **A mistake in the code before a key is trusted** would let such a machine run code on the target. That
  code is `HobDev.Host.Connection`, `HobDev.Host.Pairing`, `HobDev.Push.Srp`, the first part of
  `HobDev.Push.Protocol`, and OTP's TLS. It is the part to review first when any of it changes.

## Not checked

- Two real machines, Windows and macOS. That their firewalls ask when the host first listens is general
  knowledge. The tests listen on a private address in a network of their own, which Linux makes for them. They
  are skipped where that isn't allowed, except in CI, where a skip is a failure.
- Whether the time OpenSSL takes for SRP says anything about the words. The numbers that could show it are
  new for each caller, but this wasn't measured.

## Consequences

- Protocol version 2. Nothing speaks version 1 outside this repository.
- SRP is ours to maintain, about 150 lines with its documentation, over `:crypto`. RFC 5054's own values
  are a test. `:crypto` has no SRP in FIPS mode, so there is no pairing there.
- A caller has ten seconds to show who it is, so a machine that is very busy can't be reached. With the
  tests on two cores that eight other programs kept busy, honest callers were cut off now and then.
- When a target's address changes, the pairing holds, as it is the key that counts. The new address has
  to be given, and a host on an address that is gone has to be started again.
- Finding targets by themselves, and the Mix tasks, come later. So does showing the person at the target
  that someone tried.
