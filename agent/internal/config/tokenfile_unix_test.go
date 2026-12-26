//go:build unix

package config

import (
	"os"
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

func TestATokenFileThatOthersMayWriteIsNoted(t *testing.T) {
	for mode, want := range map[os.FileMode]bool{0o600: false, 0o444: false, 0o644: false, 0o620: true, 0o602: true, 0o666: true} {
		path := tokenFile(t, "sEcReT-0123456789abcdef\n")
		if err := os.Chmod(path, mode); err != nil {
			t.Fatal(err)
		}
		cfg, err := Load(env("AGENT_TOKEN_FILE", path), false)
		if err != nil {
			t.Fatalf("mode %04o: %v", mode, err)
		}
		if cfg.LegacyTokenOpen != want {
			t.Errorf("mode %04o: LegacyTokenOpen = %v, want %v", mode, cfg.LegacyTokenOpen, want)
		}
	}
}
