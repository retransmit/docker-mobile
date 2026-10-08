package main

import (
	"bytes"
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"

	"github.com/retransmit/docker-mobile/agent/internal/admin"
	"github.com/retransmit/docker-mobile/agent/internal/state"
)

// checkKnowingOnlyTheFolder runs the health check the way the image runs
// it: told nothing, and with nothing in its environment but where the state
// folder is. It does not know the port, and not whether the agent serves
// TLS.
func checkKnowingOnlyTheFolder(a *agent, args ...string) (code int, stderr string) {
	var out, errOut bytes.Buffer
	getenv := func(k string) string {
		if k == "AGENT_DATA" {
			return a.env["AGENT_DATA"]
		}
		return ""
	}
	code = run(context.Background(), append([]string{"healthcheck"}, args...), getenv, &out, &errOut)
	return code, errOut.String()
}

func TestTheHealthCheckAsksTheAgentWhereItListensAndHow(t *testing.T) {
	// The agents under test listen on a port of their own, not on a default
	// one, so a check that guessed would not find them.
	for name, extra := range map[string][]string{
		"an agent with its own certificate": nil,
		"an agent that serves plain HTTP":   {"AGENT_INSECURE_HTTP", "1", "AGENT_ADVERTISE", "https://docker.example.com"},
	} {
		a := startAgent(t, extra...)
		if code, errOut := checkKnowingOnlyTheFolder(a); code != 0 {
			t.Errorf("%s: a check that was told nothing: exit %d: %s", name, code, errOut)
		}
		// What the agent says counts, also against what the check was told.
		if code, errOut := checkKnowingOnlyTheFolder(a, "--insecure-http"); code != 0 {
			t.Errorf("%s: a check that was told plain HTTP: exit %d: %s", name, code, errOut)
		}
		a.stop()
		code, errOut := checkKnowingOnlyTheFolder(a)
		if code != 1 || !strings.Contains(errOut, "the agent is not running on this state folder") {
			t.Errorf("%s: after the agent stopped: exit %d, %q; want 1 and the words that no agent is running", name, code, errOut)
		}
	}
}

// An agent that holds the folder and cannot say where it listens, such as
// one from before the question existed, leaves the check with what the
// check itself was told.
func TestTheHealthCheckGoesByWhatItWasToldWhenTheAgentCannotSay(t *testing.T) {
	// A short path, for the socket.
	dataDir, err := os.MkdirTemp("", "dma")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dataDir) })
	dir, err := state.Open(dataDir)
	if err != nil {
		t.Fatal(err)
	}
	// On the admin socket, something that knows no question at all.
	adminLn, err := admin.Listen(dir)
	if err != nil {
		t.Fatal(err)
	}
	old := &http.Server{Handler: http.NotFoundHandler()}
	go old.Serve(adminLn)
	t.Cleanup(func() { old.Close() })
	// Where phones would be served, plain HTTP that knows the health check.
	served := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/healthz" {
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(served.Close)

	check := func(env map[string]string, args ...string) (int, string) {
		var out, errOut bytes.Buffer
		env["AGENT_DATA"] = dataDir
		env["AGENT_LISTEN"] = served.Listener.Addr().String()
		code := run(context.Background(), append([]string{"healthcheck"}, args...), func(k string) string { return env[k] }, &out, &errOut)
		return code, errOut.String()
	}
	if code, errOut := check(map[string]string{}, "--insecure-http"); code != 0 {
		t.Errorf("told plain HTTP on the command line: exit %d: %s", code, errOut)
	}
	if code, errOut := check(map[string]string{"AGENT_INSECURE_HTTP": "1"}); code != 0 {
		t.Errorf("told plain HTTP through the environment: exit %d: %s", code, errOut)
	}
	// Told nothing about the mode, it takes the agent to serve TLS, and
	// there is no certificate in this folder to know it by.
	code, errOut := check(map[string]string{})
	if code != 1 || !strings.Contains(errOut, "read the agent's certificate") {
		t.Errorf("told nothing about the mode: exit %d, %q; want 1 and the words about the certificate", code, errOut)
	}
}
