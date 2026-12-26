# Security

docker-mobile lets a phone control Docker on another machine. Control of
Docker is control of that machine: whoever may start a container may mount
the machine's disk into it. Everything below follows from that.

## What a phone may do

- **Full control.** Everything Docker can do, which is everything root can
  do on the machine. There is no limit by container, image or command.
- **Read-only.** What Docker says about itself and the machine (its
  version, its settings, how much disk it uses), the lists and the details
  of containers, images, networks and volumes, the history of an image,
  logs, statistics and events. Nothing that changes anything, no terminal,
  no copying of files. The agent decides this, not the app: it passes on a
  short list of requests and refuses the rest.

Read-only is not harmless. The details of a container include its
environment variables, and logs hold whatever the programs write. On many
machines that is where passwords and keys are.

A **shared token** (`AGENT_TOKEN_FILE`, `AGENT_TOKEN`) is full control for
whoever holds it. It is the same for every phone and cannot be taken from
one of them. Paired phones have a token each, which `revoke` ends.

## How a phone knows the agent, and the agent a phone

This is how the app pairs from version 1.1.0 on. The app up to 1.0.1 cannot
pair. It talks to the agent over plain HTTP with a shared token, and of this
section only the last point holds for it; see "Plain HTTP" below.

- The agent makes a key and a certificate for itself when it first starts,
  and serves TLS 1.3 with them. No certificate authority is involved. A
  phone that pairs learns the fingerprint of that key. From then on it checks
  the key on every connection before it sends anything. If another one
  answers at that address, the app sends nothing and asks, showing both
  fingerprints. Say yes only if you know why it changed, and compare it with
  `docker-mobile-agent fingerprint` on the machine.
- Pairing starts on the machine, with `docker-mobile-agent pair`, which
  shows a code. The phone proves that it has the code without sending it,
  and the proof is bound to the certificate the phone sees. Someone who
  relays or intercepts the connection learns neither the code nor a token.
- A code works once, for five minutes, and five wrong attempts void it.
  Until it is used it is a password for this machine: whoever reads it off
  the screen, or out of a log it was written to, can pair in your place.
  That is why `pair` is run inside the running agent (`docker exec`), and
  never as a container of its own, whose log would keep the code.
- The agent keeps only the hashes of the phones' tokens.
- An address that sends wrong tokens or codes is slowed down: ten failures
  in ten minutes block it for one to fifteen minutes.

## What the agent does not protect against

- **Someone who already controls the machine or its Docker.** They do not
  need the agent.
- **A phone in the wrong hands.** A phone that is unlocked, or whose storage
  can be read, is its token. Revoke it.
- **Its own state folder being read.** The folder holds the key of the
  certificate. Whoever has a copy can pose as this agent to its paired
  phones. Backups of it deserve the care the machine gets.
- **Plain HTTP.** With `AGENT_INSECURE_HTTP` the agent encrypts nothing and
  proves nothing about itself. Tokens cross the network as they are. That
  mode is for a network you trust and for a proxy in front that does TLS.
- **Being kept busy.** There is no limit on open connections. Anyone who can
  reach the port can void a pending pairing code with five wrong attempts,
  and can get an address blocked that they share with a phone, such as the
  one address of a home network. Paired phones are not affected by a block.
- **Being root in a container.** The image runs the agent as root with the
  Docker socket mounted, because the socket asks for it. The agent can be
  run without root's privileges and as another user, which limits what a
  fault in it can do inside its container. It does not limit what can be
  done through Docker.
- **What a full-control phone is told to do.** The agent does not judge
  requests from a phone with full control.

The way the pairing code is proven is the project's own design, built from
standard parts (HMAC-SHA256 and PBKDF2). It has not been audited by anyone
outside the project.

## Releases

Images and archives are built by a workflow in this repository from a tag,
and can be checked against it: see
[Checking a release](agent/README.md#checking-a-release).

Fixes go into the next release. Older releases are not patched.

## Reporting a problem

If you find a way around any of the above, please report it privately: on
GitHub, open the repository's Security tab and choose "Report a
vulnerability". If that is not offered, open an issue that says only that
you have something to report, without the details, and you will be
contacted.
