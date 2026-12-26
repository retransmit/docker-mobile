package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"runtime"
	"runtime/debug"
	"time"

	"github.com/retransmit/docker-mobile/agent/internal/admin"
	"github.com/retransmit/docker-mobile/agent/internal/config"
	"github.com/retransmit/docker-mobile/agent/internal/tlsid"
)

func cmdFingerprint(args []string, getenv func(string) string, stdout io.Writer) error {
	if done, err := parseArgs(flag.NewFlagSet("fingerprint", flag.ContinueOnError), args, "fingerprint", stdout); done || err != nil {
		return err
	}
	dataDir := config.DataDir(getenv)
	fp, err := tlsid.ReadFingerprint(dataDir)
	if errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("no certificate in %s: the agent has not run yet, or it runs with --insecure-http", dataDir)
	}
	if err != nil {
		return err
	}
	fmt.Fprintln(stdout, fp.Display())
	return nil
}

// cmdHealthcheck asks the agent on this machine for /healthz.
//
// Where the agent listens, and whether over TLS, it asks the agent itself,
// through the admin socket in the state folder. So an agent that was started
// with --insecure-http, or on another address, is found by a check that was
// told nothing, which is the check the image runs. Where no agent holds the
// folder, the check says so.
//
// Where the agent cannot be asked, what the check itself was told decides:
// its own flag, AGENT_LISTEN and AGENT_INSECURE_HTTP. That is so when the
// socket is out of reach for the user who runs the check, when the agent is
// one from before it knew the question, and when no answer comes that can
// be read. A check that fails on that way says as well why the agent could
// not be asked: it is often the better hint.
//
// Over TLS it trusts exactly the certificate in the state folder. Besides
// these three settings it reads where the state folder is, and nothing else
// of the configuration: it runs every few seconds for as long as the agent
// does, and has no business with the shared token.
func cmdHealthcheck(ctx context.Context, args []string, getenv func(string) string, stdout io.Writer) error {
	fs := flag.NewFlagSet("healthcheck", flag.ContinueOnError)
	insecure := fs.Bool("insecure-http", false, "the agent serves plain HTTP; counts only where the running agent cannot be asked")
	if done, err := parseArgs(fs, args, "healthcheck [--insecure-http]", stdout); done || err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	dataDir := config.DataDir(getenv)
	at, notAsked := admin.NewClient(dataDir).Listening(ctx)
	if notAsked == nil {
		return askHealth(ctx, dataDir, at.Addr, !at.TLS)
	}
	if errors.Is(notAsked, admin.ErrNotRunning) {
		return notAsked
	}
	addr, plain, err := config.Listen(getenv, *insecure)
	if err == nil {
		err = askHealth(ctx, dataDir, addr, plain)
	}
	if err != nil {
		return fmt.Errorf("%w (and the agent could not be asked where it listens: %v)", err, notAsked)
	}
	return nil
}

// askHealth asks the agent that listens on addr for /healthz: over plain
// HTTP, or over TLS with exactly the certificate in the state folder.
func askHealth(ctx context.Context, dataDir, addr string, plain bool) error {
	host, port, err := net.SplitHostPort(addr)
	if err != nil {
		return err
	}
	if ip := net.ParseIP(host); host == "" || (ip != nil && ip.IsUnspecified()) {
		host = "127.0.0.1"
	}
	scheme := "http"
	transport := &http.Transport{}
	if !plain {
		scheme = "https"
		transport.TLSClientConfig, err = tlsid.LocalClientConfig(dataDir)
		if err != nil {
			return fmt.Errorf("read the agent's certificate: %w", err)
		}
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, scheme+"://"+net.JoinHostPort(host, port)+"/healthz", nil)
	if err != nil {
		return err
	}
	resp, err := (&http.Client{Transport: transport}).Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("the agent answered %s", resp.Status)
	}
	return nil
}

func cmdVersion(args []string, stdout io.Writer) error {
	if done, err := parseArgs(flag.NewFlagSet("version", flag.ContinueOnError), args, "version", stdout); done || err != nil {
		return err
	}
	fmt.Fprintln(stdout, versionLine())
	return nil
}

// versionLine is what the version command prints. The commit and the build
// time are the ones stamped in at build time; a build without them shows
// what the Go tool recorded about the checkout, and "unknown" when it
// recorded nothing, as in a build from a source archive.
func versionLine() string {
	c, b := commit, built
	if info, ok := debug.ReadBuildInfo(); ok {
		for _, s := range info.Settings {
			switch {
			case s.Key == "vcs.revision" && c == "":
				c = s.Value
			case s.Key == "vcs.time" && b == "":
				b = s.Value
			}
		}
	}
	if len(c) > 12 {
		c = c[:12]
	}
	if c == "" {
		c = "unknown"
	}
	if b == "" {
		b = "unknown"
	}
	return fmt.Sprintf("docker-mobile-agent %s (commit %s, built %s, %s)", version, c, b, runtime.Version())
}
