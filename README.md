# docker-mobile

Open-source, self-hostable mobile app (Flutter, iOS + Android) for full control of
Docker from your phone.

## Layout
- `agent/` - Go companion agent: authenticated transparent proxy to the Docker socket.
  [Its guide](agent/README.md) covers installing, pairing and upgrading it.
- `app/`   - Flutter app.

## Install the agent
The agent runs on the machine whose Docker you want to control. The app up to
1.0.1 talks to it over plain HTTP with a shared token:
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
In the app, enter that machine's address, port 8080 and the token, which is the
one line in the file (`sudo cat agent_token`).

Plain HTTP is for a network you trust: the token is all that stands between that
network and root on the machine. Docker opens a published port past a firewall of
the host such as ufw; to limit who reaches it, publish it on one address of the
machine, as in `-p 192.168.1.10:8080:8080`. The agent can also serve TLS with a certificate
of its own and pair each phone with a code. That is its default, and it needs a
version of the app that is not released yet.

[The agent's guide](agent/README.md) has both setups, Compose files, a systemd
unit, running behind a proxy, and upgrading. [SECURITY.md](SECURITY.md) says what
the agent protects against and what it does not.

## Run the agent from source (dev)
```
cd agent
export AGENT_TOKEN="$(openssl rand -hex 24)"; echo "$AGENT_TOKEN"
AGENT_DATA=./.agent-data go run ./cmd/agent --insecure-http
```
That is the agent the way the app expects it, over plain HTTP on `:8080`, with
the token that is printed. Without `--insecure-http` and the token it serves TLS on `:8443` with a certificate of its
own, and phones are paired with it:
```
unset AGENT_TOKEN
AGENT_DATA=./.agent-data go run ./cmd/agent
AGENT_DATA=./.agent-data go run ./cmd/agent pair
AGENT_DATA=./.agent-data go run ./cmd/agent devices
AGENT_DATA=./.agent-data go run ./cmd/agent revoke <id>
```
On Docker Desktop point it at the exposed TCP API with
`DOCKER_HOST=tcp://127.0.0.1:2375`. `go run ./cmd/agent help` lists every command
and setting.

## Run the app (dev)
```
cd app
flutter run
```
Enter the agent's host, port, and token on the connection screen.

## Test
```
cd agent && go test ./...
cd app && flutter test
```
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
