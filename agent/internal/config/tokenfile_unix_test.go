//go:build unix

package config

import (
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestATokenFileThatIsAPipeIsRefusedAtOnce(t *testing.T) {
	path := filepath.Join(t.TempDir(), "pipe")
	if err := syscall.Mkfifo(path, 0o600); err != nil {
		t.Fatal(err)
	}
	// Opening a pipe that nobody writes to does not return. The agent must
	// not try: it would never start.
	done := make(chan error, 1)
	go func() {
		_, err := Load(env("AGENT_TOKEN_FILE", path), false)
		done <- err
	}()
	select {
	case err := <-done:
		if err == nil || !strings.Contains(err.Error(), "AGENT_TOKEN_FILE") || !strings.Contains(err.Error(), "is not a file") {
			t.Fatalf("err = %v, want one that names AGENT_TOKEN_FILE and says that it is not a file", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("Load is still waiting on the pipe after five seconds")
	}
}
