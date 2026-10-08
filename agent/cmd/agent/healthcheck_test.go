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

// notRunning is all a health check says when no agent holds the folder.
const notRunning = "docker-mobile-agent: the agent is not running on this state folder\n"

// healthcheck runs the health check with env as its whole environment.
func healthcheck(env map[string]string, args ...string) (code int, stderr string) {
	var out, errOut bytes.Buffer
	code = run(context.Background(), append([]string{"healthcheck"}, args...), func(k string) string { return env[k] }, &out, &errOut)
	return code, errOut.String()
}

// checkKnowingOnlyTheFolder runs the health check the way the image runs
// it: told nothing, and with nothing in its environment but where the state
// folder is. It does not know the port, and not whether the agent serves
// TLS.
func checkKnowingOnlyTheFolder(a *agent, args ...string) (code int, stderr string) {
	return healthcheck(map[string]string{"AGENT_DATA": a.env["AGENT_DATA"]}, args...)
}

// emptyFolder makes a folder with a short path, as the admin socket needs.
func emptyFolder(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("", "dma")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	return dir
}

// answersHealth serves plain HTTP that knows the health check and nothing
// else of an agent, and returns its address.
func answersHealth(t *testing.T) string {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/healthz" {
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(srv.Close)
	return srv.Listener.Addr().String()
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
		if code, errOut := checkKnowingOnlyTheFolder(a); code != 1 || errOut != notRunning {
			t.Errorf("%s: after the agent stopped: exit %d, %q; want 1 and %q", name, code, errOut, notRunning)
		}
	}
}

// The check is asked about the agent on this state folder, not about a
// port. Where no agent holds the folder it fails, whatever answers at the
// address it was told.
func TestTheHealthCheckOfAFolderWithoutAnAgentFailsWhateverAnswersElsewhere(t *testing.T) {
	env := map[string]string{"AGENT_DATA": emptyFolder(t), "AGENT_LISTEN": answersHealth(t)}
	if code, errOut := healthcheck(env, "--insecure-http"); code != 1 || errOut != notRunning {
		t.Errorf("exit %d, %q; want 1 and %q", code, errOut, notRunning)
	}
}

// An agent that holds the folder and cannot say where it listens, such as
// one from before the question existed, leaves the check with what the
// check itself was told.
func TestTheHealthCheckGoesByWhatItWasToldWhenTheAgentCannotSay(t *testing.T) {
	dataDir := emptyFolder(t)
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
	served := answersHealth(t)

	if code, errOut := healthcheck(map[string]string{"AGENT_DATA": dataDir, "AGENT_LISTEN": served}, "--insecure-http"); code != 0 {
		t.Errorf("told plain HTTP on the command line: exit %d: %s", code, errOut)
	}
	if code, errOut := healthcheck(map[string]string{"AGENT_DATA": dataDir, "AGENT_LISTEN": served, "AGENT_INSECURE_HTTP": "1"}); code != 0 {
		t.Errorf("told plain HTTP through the environment: exit %d: %s", code, errOut)
	}
	// Told nothing about the mode, it takes the agent to serve TLS, and
	// there is no certificate in this folder to know it by. It says that,
	// and why it went by what it was told.
	code, errOut := healthcheck(map[string]string{"AGENT_DATA": dataDir, "AGENT_LISTEN": served})
	if code != 1 || !strings.Contains(errOut, "read the agent's certificate") ||
		!strings.Contains(errOut, "(and the agent could not be asked where it listens: the agent answered 404 Not Found)") {
		t.Errorf("told nothing about the mode: exit %d, %q; want 1, the words about the certificate, and why the agent was not asked", code, errOut)
	}
}
