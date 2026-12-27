# docker-mobile

Open-source, self-hostable mobile app (Flutter, iOS + Android) for full control of
Docker from your phone.

## Layout
- `agent/` - Go companion agent: authenticated transparent proxy to the Docker socket.
  [Its guide](agent/README.md) covers installing, pairing and upgrading it.
- `app/`   - Flutter app.

## Get started

**1. Start the agent** on the machine whose Docker you want to control. Put that
machine's address in place of `my-server.lan`:
```
docker run -d --name docker-mobile-agent --restart unless-stopped \
  -p 8443:8443 \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v docker-mobile-agent:/data \
  -e AGENT_ADVERTISE=my-server.lan \
  ghcr.io/retransmit/docker-mobile-agent
```

**2. Install the app** on your phone, version 1.1.0 or later: the APK is on the
[releases page](https://github.com/retransmit/docker-mobile/releases/latest).

**3. Pair them.** Show a code on the machine:
```
docker exec -it docker-mobile-agent docker-mobile-agent pair
```
In the app, add a connection and choose "Scan QR code", or enter the address and
the code by hand. For a phone that may look but not change anything, use
`pair --read-only`.

The connection is encrypted, and the app remembers the agent's certificate. A
phone with full control is as good as root on that machine, and Docker opens a
published port past a firewall of the host such as ufw. To limit who reaches it,
publish it on one address of the machine, as in `-p 192.168.1.10:8443:8443`.

[The agent's guide](agent/README.md) has Compose files, a systemd unit, running
behind a proxy, plain HTTP with a shared token for the app up to 1.0.1, and
upgrading. [SECURITY.md](SECURITY.md) says what the agent protects against and
what it does not. The app can also connect without the agent, over SSH or to a
Docker daemon that serves TLS.

## Run the agent from source (dev)
```
cd agent
AGENT_DATA=./.agent-data go run ./cmd/agent
```
It serves TLS on `:8443` with a certificate of its own. While it runs, phones are
paired and managed from a second terminal in the same folder:
```
AGENT_DATA=./.agent-data go run ./cmd/agent pair
AGENT_DATA=./.agent-data go run ./cmd/agent devices
AGENT_DATA=./.agent-data go run ./cmd/agent revoke <id>
```
Over plain HTTP, on `:8080` and with the shared token that is printed:
```
export AGENT_TOKEN="$(openssl rand -hex 24)"; echo "$AGENT_TOKEN"
AGENT_DATA=./.agent-data go run ./cmd/agent --insecure-http
```
On Docker Desktop point it at the exposed TCP API with
`DOCKER_HOST=tcp://127.0.0.1:2375`. `go run ./cmd/agent help` lists every command
and setting.

## Run the app (dev)
```
cd app
flutter run
```
Then pair it with an agent, or enter the address, port and token of one that
runs over plain HTTP.

## Test
```
cd agent && go test ./...
cd app && flutter test
```
`app/e2e/run.sh IMAGE` runs the app's own code against an agent image in front of
the Docker of the machine it runs on. `app/e2e/update.sh IMAGE` does the same for
updating containers.

The image, the Compose files and the release archives have tests of their own
in `agent/scripts`, which need Linux and Docker:
```
docker build -f agent/Dockerfile -t docker-mobile-agent:test .
agent/scripts/context-test.sh
agent/scripts/image-test.sh docker-mobile-agent:test
agent/scripts/compose-test.sh docker-mobile-agent:test
agent/scripts/release-test.sh
```
The systemd unit has one too, `agent/scripts/unit-test.sh`. It installs the
agent on the machine it runs on and removes it again, so it is meant for a
machine that is thrown away afterwards, and CI runs it.
