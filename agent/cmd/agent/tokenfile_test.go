package main

import (
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestTheSharedTokenCanComeFromAFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "shared")
	if err := os.WriteFile(path, []byte(shared+"\r\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	a := startAgent(t, "AGENT_TOKEN_FILE", path)
	log := a.log.String()
	if !strings.Contains(log, "the token in AGENT_TOKEN_FILE is set") || !strings.Contains(log, "the token in AGENT_TOKEN_FILE is short") {
		t.Fatalf("the log lacks the notice or the warning about the shared token: %s", log)
	}
	if strings.Contains(log, shared) {
		t.Fatal("the shared token is in the log")
	}
	p := a.pinned(shared)
	if got := p.status("GET", "/v1.45/containers/json"); got != http.StatusOK {
		t.Fatalf("code = %d, want 200", got)
	}
	p.token = "wrong"
	if got := p.status("GET", "/containers/json"); got != http.StatusUnauthorized {
		t.Fatalf("code = %d, want 401", got)
	}
}

func TestTheHealthCheckDoesNotReadTheTokenFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "shared")
	if err := os.WriteFile(path, []byte(shared+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	a := startAgent(t, "AGENT_TOKEN_FILE", path)
	// The agent has read the token. The file may go, and with it the right
	// of anything else to read it: the health check asks the agent how it
	// is, and needs no token for that.
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if code, _, errOut := a.command("healthcheck"); code != 0 {
		t.Fatalf("healthcheck of a running agent whose token file is gone: exit %d: %s", code, errOut)
	}
	p := a.pinned(shared)
	if got := p.status("GET", "/v1.45/containers/json"); got != http.StatusOK {
		t.Fatalf("the agent itself after its token file is gone: code = %d, want 200", got)
	}
}

func TestATokenFileThatIsMissingStopsTheAgentWithOneLine(t *testing.T) {
	runCommandCases(t, []commandCase{
		{name: "a token file that is not there", env: []string{"AGENT_TOKEN_FILE", filepath.Join(t.TempDir(), "not-there")}, code: 1, inStderr: "docker-mobile-agent: AGENT_TOKEN_FILE names a file that cannot be used: "},
		{name: "the token itself where the file belongs", env: []string{"AGENT_TOKEN_FILE", shared}, code: 1,
			stderrIs: "docker-mobile-agent: AGENT_TOKEN_FILE must be the full path of the file that holds the token; if it holds the token itself, put that into a file and name the file here\n"},
		{name: "both token settings", env: []string{"AGENT_TOKEN", shared, "AGENT_TOKEN_FILE", "anything"}, code: 1,
			stderrIs: "docker-mobile-agent: AGENT_TOKEN and AGENT_TOKEN_FILE are both set: use one of them\n"},
		{name: "help names the token file", args: []string{"help"}, code: 0, inStdout: "AGENT_TOKEN_FILE      file that holds the shared token, in place of AGENT_TOKEN"},
	})
}
