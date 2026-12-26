# docker-mobile agent

The agent runs on the machine whose Docker you want to control, and is what
the docker-mobile app connects to. It is one static program. It serves TLS
with a certificate of its own, pairs phones with a code, gives each phone a
token of its own, and passes their requests on to the Docker daemon.

Whoever can use the agent with full control is root on that machine, because
Docker is. Read [SECURITY.md](https://github.com/retransmit/docker-mobile/blob/main/SECURITY.md)
before you put it on a network.

- [Which setup for which app](#which-setup-for-which-app)
- [Install with Docker](#install-with-docker)
- [Pair a phone](#pair-a-phone)
- [Manage paired phones](#manage-paired-phones)
- [Plain HTTP with a shared token](#plain-http-with-a-shared-token)
- [Behind a reverse proxy](#behind-a-reverse-proxy)
- [Without Docker: the binary and systemd](#without-docker-the-binary-and-systemd)
- [Settings](#settings)
- [The state folder](#the-state-folder)
- [Upgrading](#upgrading)
- [Checking a release](#checking-a-release)
- [Health and logs](#health-and-logs)

## Which setup for which app

- **The app from 1.1.0 on** pairs with the agent and uses its certificate.
  That is the default, and what this guide describes first.
- **The app up to 1.0.1** cannot pair and cannot use the agent's certificate.
  It connects over plain HTTP with one shared token: see
  [Plain HTTP with a shared token](#plain-http-with-a-shared-token). Better,
  update the app.

## Install with Docker

On the machine whose Docker you want to control:

```
docker run -d --name docker-mobile-agent --restart unless-stopped \
  -p 8443:8443 \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v docker-mobile-agent:/data \
  -e AGENT_ADVERTISE=my-server.lan \
  ghcr.io/retransmit/docker-mobile-agent
```

- `-p 8443:8443` is the port phones connect to. Docker opens a published
  port past a firewall of the host such as ufw. To limit who reaches it,
  publish it on one address of the machine (`-p 192.168.1.10:8443:8443`) or
  filter in front of the machine.
- `/var/run/docker.sock` is the Docker of this machine.
- `/data` holds the agent's key, its certificate and the paired phones. Give
  it a volume of its own, as here. See [The state folder](#the-state-folder)
  before you use a folder of the host instead.
- `AGENT_ADVERTISE` is the address phones reach this machine at, as a host
  name or an IP address. It goes into the pairing code, so that nobody has to
  type it. If you publish another port, add it: `my-server.lan:9443`.
- `-e AGENT_NAME="Home server"` sets what the phone calls this machine while
  pairing. Without it, that is the id of the container.

`docker ps` shows the container as `healthy` after a few seconds (after half
a minute with a Docker before 25), and `docker logs docker-mobile-agent`
shows the fingerprint of its certificate.

The image is for amd64 and arm64, and is tested with Docker on Linux. It has
not been tried on Docker Desktop (Windows, macOS), where the same settings
should apply. Keep `/data` on a volume there, not on a folder of the host,
and in PowerShell write the command on one line.

The agent needs nothing of root's but the Docker socket. You can take the
rest away by adding `--read-only --cap-drop ALL --security-opt no-new-privileges`
to the command. The Compose file below does.

This guide is about Docker as it is usually installed. Rootless Docker, user
namespace remapping and SELinux in enforcing mode each need settings of their
own (where the socket is, who owns the state folder, a label on the socket),
which it does not cover.

### With Compose

Download [compose.yaml](https://github.com/retransmit/docker-mobile/blob/main/agent/deploy/compose.yaml),
set `AGENT_ADVERTISE` and `AGENT_NAME` in it, and start it:

```
docker compose up -d
```

It uses the same volume as the command above, `docker-mobile-agent`, so one
can take the place of the other. Compose then warns that it did not make
the volume, and uses it.

### As another user than root

The image runs the agent as root, because that is who may use the Docker
socket on most machines. It can run as any user that may use the socket. The
state folder must then belong to that user, so it has to be a folder of the
host that you make for it:

```
sudo install -d -m 0700 -o 10001 -g 10001 /srv/docker-mobile-agent
docker run -d --name docker-mobile-agent --restart unless-stopped \
  --user 10001:10001 --group-add "$(stat -c %g /var/run/docker.sock)" \
  -p 8443:8443 \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v /srv/docker-mobile-agent:/data \
  -e AGENT_ADVERTISE=my-server.lan \
  ghcr.io/retransmit/docker-mobile-agent
```

This keeps a fault in the agent from being root inside its container. It
does not change what the agent can do through Docker. A file with a shared
token (see below) must then belong to that user as well.

## Pair a phone

```
docker exec -it docker-mobile-agent docker-mobile-agent pair
```

With Compose: `docker compose exec agent docker-mobile-agent pair`.

This shows a QR code to scan with the app, and below it the same thing for
typing: the address, a code of 12 characters and the fingerprint of the
certificate. The code works once, for five minutes, and five wrong attempts
void it. The command waits until a phone has paired and says which.

- `pair --read-only` pairs a phone that can look but not change anything.
- `pair --name "Anna's phone"` names the phone; otherwise it names itself.
- `pair --host my-server.lan` puts another address into this one code.
- `pair --invert` draws the QR code for a light terminal, `pair --no-qr`
  leaves it out.

Always run `pair` like this, inside the running agent. Started as the
command of a container of its own (`docker run ... pair`), what it prints,
the code included, ends up in that container's log.

## Manage paired phones

```
docker exec docker-mobile-agent docker-mobile-agent devices
docker exec docker-mobile-agent docker-mobile-agent revoke <id>
docker exec docker-mobile-agent docker-mobile-agent fingerprint
```

`devices` lists the phones with their id, name, access and when they were
last seen. `revoke` removes one: its token stops working and its open
streams and terminals end at once. `fingerprint` prints what a phone should
see when it connects.

A phone with **full control** can do everything Docker can. A **read-only**
phone can see what Docker says about itself and the machine (its version,
its settings, how much disk it uses), the lists and the details of
containers, images, networks and volumes, the history of an image, logs,
statistics and events. It cannot start, stop, create, remove or change
anything, open a terminal, or copy files. Note that the details of a
container include its environment variables, and that logs often hold
secrets too.

## Plain HTTP with a shared token

This is how the app up to 1.0.1 connects (later ones still can), and how the
agent runs behind a proxy that does TLS. In this mode the agent encrypts nothing: use it on a
network you trust, through a VPN, or behind such a proxy.

Make a token, give the file to root, and start the agent with it:

```
( umask 077; openssl rand -hex 24 > agent_token )
sudo chown root: agent_token
docker run -d --name docker-mobile-agent --restart unless-stopped \
  -p 8080:8080 \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v docker-mobile-agent:/data \
  -v "$PWD/agent_token:/run/secrets/agent_token:ro" \
  -e AGENT_INSECURE_HTTP=1 \
  -e AGENT_TOKEN_FILE=/run/secrets/agent_token \
  ghcr.io/retransmit/docker-mobile-agent
```

In the app, enter this machine's address, port 8080, and the token, which is
the one line in the file (`sudo cat agent_token`).

With Compose: [compose.plain-http.yaml](https://github.com/retransmit/docker-mobile/blob/main/agent/deploy/compose.plain-http.yaml),
with the file `agent_token` next to it.

- The token gives full control to whoever holds it, and it cannot be taken
  from one phone alone. Docker opens the published port past a firewall of
  the host such as ufw: to limit who reaches it, publish it on one address of
  the machine (`-p 192.168.1.10:8080:8080`).
- The token needs at least 16 characters; the agent warns
  below 32. It also warns when others than the owner may write the file.
  The agent reads the file when it starts: after changing the
  token, start the agent again.
- The file belongs to the user the agent runs as, which is root, and is
  closed to everyone else. An agent that was given none of root's privileges
  (`--cap-drop ALL`, and the Compose files) cannot read a file that belongs
  to someone else and is closed to others. Docker Desktop, where this was
  not tried, may need the `chown` left out.
- Hand the token over as a file, as above, and not as `-e AGENT_TOKEN=...`.
  What is in a container's environment can be read by anything that may
  inspect the container, a read-only phone included.
- On Windows, write the file as plain text. Windows PowerShell writes UTF-16
  with `>`, which the agent refuses; use
  `Set-Content -Encoding ascii agent_token <token>`.

## Behind a reverse proxy

Run the agent over plain HTTP as above, publish its port to the proxy alone
(`-p 127.0.0.1:8080:8080`), and let the proxy serve it under a name with a
real certificate. With Caddy that is:

```
docker.example.com {
	reverse_proxy 127.0.0.1:8080
}
```

Tell the agent the address phones use, as a URL, so that pairing codes lead
there: `-e AGENT_ADVERTISE=https://docker.example.com`. An IPv6 address in
such a URL needs brackets, as in `https://[2001:db8::1]`. `pair --host` can
replace the host of that address for one code, not its scheme.

What the proxy has to do:

- serve the agent at the root of its address, not under a path;
- pass WebSocket connections through, which is what terminals use;
- pass streams through as they come and leave them open: logs, statistics
  and events run until the phone closes them.

The agent slows down an address that sends wrong tokens. Behind a proxy
every phone comes from the proxy's address, so one phone's mistakes can
block pairing and every phone that uses the shared token (paired phones get
through): limit attempts at the proxy as well. The same holds wherever
Docker itself relays the connections, which Docker Desktop is said to do.
The agent ignores `X-Forwarded-For`.

## Without Docker: the binary and systemd

The archives of a [release](https://github.com/retransmit/docker-mobile/releases)
hold the same program for Linux (amd64, arm64, armv7) and macOS (amd64,
arm64), with the licence, the notices of the software it is built from, this
guide and, for Linux, a systemd unit. Download the one for the machine, and
as root:

```
tar -xzf docker-mobile-agent_0.1.0_linux_amd64.tar.gz
cd docker-mobile-agent_0.1.0_linux_amd64
install -m 0755 docker-mobile-agent /usr/local/bin/docker-mobile-agent
install -m 0644 docker-mobile-agent.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now docker-mobile-agent
docker-mobile-agent pair
```

The unit runs the agent as root, which is who may use the Docker socket, and
takes everything else of root's away from it. Its state is in
`/var/lib/docker-mobile-agent`. The commands `pair`, `devices`, `revoke` and
`fingerprint` are run as root too.

Settings go into a drop-in, made with `systemctl edit docker-mobile-agent`
and taken up by `systemctl restart docker-mobile-agent`:

```
[Service]
Environment=AGENT_ADVERTISE=my-server.lan
Environment="AGENT_NAME=Home server"
```

For the app up to 1.0.1, which needs plain HTTP and a shared token, make the
token as root:

```
install -d -m 0700 /etc/docker-mobile-agent
( umask 077; openssl rand -hex 24 > /etc/docker-mobile-agent/token )
```

and give the service this drop-in:

```
[Service]
Environment=AGENT_INSECURE_HTTP=1
Environment=AGENT_TOKEN_FILE=/etc/docker-mobile-agent/token
```

Take `AGENT_ADVERTISE=my-server.lan` out of the drop-in if you set it before:
over plain HTTP the agent does not start with a bare host name there, only
with the URL of a proxy, as in `https://docker.example.com`.

The unit lets the agent listen on ports from 1024 up, which the defaults
are.

Run by hand, the program needs a state folder it may use and the Docker
socket: `AGENT_DATA=$HOME/.docker-mobile-agent docker-mobile-agent`. On
macOS, `DOCKER_HOST` has to name the socket of your Docker as well.

## Settings

| Setting | What it is | Default |
|---|---|---|
| `AGENT_LISTEN` | address the agent listens on | `:8443`, or `:8080` over plain HTTP |
| `AGENT_DATA` | the state folder | `/data` in the image, else `/var/lib/docker-mobile-agent` |
| `AGENT_ADVERTISE` | address phones reach the agent at, for pairing codes: `host` or `host:port`; over plain HTTP the URL of the proxy | none: the app asks |
| `AGENT_NAME` | what the phone calls this machine while pairing | the host name |
| `AGENT_INSECURE_HTTP` | `1` serves plain HTTP (the same as the argument `--insecure-http`) | off |
| `AGENT_TOKEN_FILE` | full path of a file that holds a shared token | none |
| `AGENT_TOKEN` | a shared token; prefer the file | none |
| `DOCKER_HOST` | the Docker daemon | `unix:///var/run/docker.sock` |

`docker-mobile-agent help` lists the commands and these settings, and every
command shows its options with `--help`.

## The state folder

The state folder holds the key of the agent's certificate, the certificate
and the list of paired phones. The agent is strict about it, because whoever
can write there can make themselves a paired phone:

- it must belong to the user the agent runs as;
- it must hold nothing but the agent's own files, and each of them must
  belong to that user, be no link, and be closed to writing by anyone else,
  as the agent makes them;
- nobody else may be able to write to it. A folder that its group or others
  can write to is taken only while it is empty, and is closed to them then;
- the folders above it should be writable for that user and root alone:
  whoever can rename the folder can put another in its place.

A volume made by Docker for the agent meets all of this, and so does the
folder systemd makes. A folder of the host has to be made for the agent,
with the right owner (see [As another user than root](#as-another-user-than-root)).
The file system must keep owners and permissions. A folder of a Windows host
or a network share that does not is refused, at the latest when the agent
starts for the second time, and so is a volume that a platform opens up for
a group on every mount.

When the agent refuses its folder it says why in one line. The refusals that
have to do with who owns it, what is in it and who can write to it read like
this (the folder here is `/data`):

- `state folder /data belongs to another user`: the folder itself does. Run
  the agent as that user. Give the folder to the user it runs as only if
  nobody else could have put anything in it.
- `state folder /data holds other files`: give the agent a folder of its own.
- `state folder /data: "tls.key" in it`, with one of the agent's names: that
  one thing in the folder is a link, belongs to another user, or can be
  written by others, and the line says which. Remove it if it is not the
  agent's. After putting a copy of the folder back, give its files to the
  user the agent runs as.
- `state folder /data: other users could write to it`: if it is the agent's
  own folder and nobody else has had access, taking the write permission
  away is enough, and the agent says so. For a folder that is `chmod go-w`
  on it; for the volume of a container, which has no shell of its own:
  `docker run --rm -v docker-mobile-agent:/data alpine:3 chmod go-w /data`.
  Otherwise empty it and pair the phones again.

Keep copies of this folder as safe as the machine itself: with the key in
it, someone else can pose as this agent to its paired phones. If the folder
is lost, the agent makes a new key, and every phone has to be paired again.
The tokens of phones are not in it, only their hashes.

One agent uses one state folder, and a second agent on the same folder
refuses to start.

## Upgrading

The volume keeps the key and the paired phones, so a new container is the
same agent to them:

```
docker pull ghcr.io/retransmit/docker-mobile-agent
docker rm -f docker-mobile-agent
docker run ...   # the command it was started with
```

With Compose: `docker compose pull && docker compose up -d`. With systemd:
replace the binary and `systemctl restart docker-mobile-agent`.

`ghcr.io/retransmit/docker-mobile-agent` without a tag is the latest
release. To decide yourself when to upgrade, name a version:
`ghcr.io/retransmit/docker-mobile-agent:0.1.0`.

### Coming from the agent as it was before its first release

The agent that was run from the source of this repository before there were
releases differs in these points:

- It serves TLS with its own certificate on port 8443 by default. The app up
  to 1.0.1 cannot use that: run it over plain HTTP, on port 8080 as before,
  as described above.
- `AGENT_TOKEN` is optional. When it is set it must be at least 16
  characters, with no spaces around it; the old example value `dev-secret`
  is refused.
- The agent keeps a state folder, also over plain HTTP.
- Ten wrong tokens or pairing attempts within ten minutes from one address
  block that address for 1 to 15 minutes.
- Requests with an `Origin` header are refused, request bodies are limited
  to 16 MiB except for builds, image loads and uploads into a container,
  and errors are answered as JSON.
- Stopping the agent can take up to five seconds while open streams are
  ended.

| App | Agent | Result |
|---|---|---|
| from 1.1.0 on | with its own certificate (the default) | pairs and connects |
| from 1.1.0 on | over plain HTTP with a shared token | connects |
| up to 1.0.1 | over plain HTTP with a shared token | connects |
| up to 1.0.1 | with its own certificate (the default) | does not connect |

## Checking a release

Every release is built by the workflow in this repository from a tag
`agent/vX.Y.Z`, and says so in a way that can be checked. The examples are
for version 0.1.0.

The archives, with their checksums and with GitHub's record of how they were
built:

```
sha256sum -c --ignore-missing SHA256SUMS
gh attestation verify docker-mobile-agent_0.1.0_linux_amd64.tar.gz --repo retransmit/docker-mobile \
  --signer-workflow retransmit/docker-mobile/.github/workflows/release-agent.yml \
  --source-ref refs/tags/agent/v0.1.0
```

The image, which is signed by that workflow for that tag (this needs cosign
2.6.3 or later):

```
cosign verify ghcr.io/retransmit/docker-mobile-agent:0.1.0 \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity https://github.com/retransmit/docker-mobile/.github/workflows/release-agent.yml@refs/tags/agent/v0.1.0
```

Both name the tag: a file or an image of another version does not pass for
this one.

`docker-mobile-agent version` prints the version, the commit it was built
from and the Go it was built with.

## Health and logs

- `GET /healthz` answers `ok` without a token. `docker-mobile-agent
  healthcheck` asks the running agent where it listens and then asks that
  port; it is what the image's health check runs, however the agent was
  started. Point monitors at one of the two; a monitor that sends
  `OPTIONS *` gets an error.
- The agent writes its log to standard error: a line when it starts, a line
  for each request but the health check's, with the phone, the path, the
  status and the time it took, and a line for a failed sign-in per address
  and second. Tokens, pairing codes and what requests carry are never
  written. Nothing rotates this log but what collects it: the Compose files
  here limit what Docker keeps, and under systemd it goes to the journal.
- `pair`, `devices`, `revoke` and `healthcheck` say `the agent is not
  running on this state folder` when they find none there. They must run as
  the same user as the agent and with the same `AGENT_DATA`, which inside
  the agent's container they do.
- A phone that is answered `429 Too Many Requests` has sent too many wrong
  tokens or codes from its address; the `Retry-After` of the answer says how
  many seconds to wait.
