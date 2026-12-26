package main

import (
	"runtime"
	"strings"
	"testing"
)

func TestTheVersionLineShowsWhatTheBuildStampedIn(t *testing.T) {
	oldVersion, oldCommit, oldBuilt := version, commit, built
	t.Cleanup(func() { version, commit, built = oldVersion, oldCommit, oldBuilt })

	version, commit, built = "1.2.3", "0123456789abcdef0123456789abcdef01234567", "2026-10-08T09:10:11Z"
	want := "docker-mobile-agent 1.2.3 (commit 0123456789ab, built 2026-10-08T09:10:11Z, " + runtime.Version() + ")"
	if got := versionLine(); got != want {
		t.Fatalf("versionLine() = %q, want %q", got, want)
	}

	// Without a stamp the line still has all its parts: what the Go tool
	// recorded, or "unknown".
	version, commit, built = "dev", "", ""
	got := versionLine()
	if !strings.HasPrefix(got, "docker-mobile-agent dev (commit ") || !strings.Contains(got, ", built ") || strings.Contains(got, "commit ,") || strings.Contains(got, "built ,") {
		t.Fatalf("versionLine() without a stamp = %q", got)
	}
}
