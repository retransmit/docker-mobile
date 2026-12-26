package state

import (
	"bytes"
	"errors"
	"log/slog"
	"os"
	"strings"
	"testing"
	"time"
)

func TestAFailedLastSeenWriteWaitsAMinuteAndIsReportedOnce(t *testing.T) {
	d := openTemp(t)
	c := newClock()
	s, _ := LoadDevices(d, c.now)
	// One goroutine writes to the buffer and reads it: this test.
	var log bytes.Buffer
	s.Log = slog.New(slog.NewTextHandler(&log, nil))
	_, token, err := s.Add("phone", RoleFull)
	if err != nil {
		t.Fatal(err)
	}
	seen := func() {
		t.Helper()
		if _, ok := s.Authenticate(token); !ok {
			t.Fatal("the device stopped working although only a write failed")
		}
	}
	const failed, again = "cannot be written", "are written again"
	count := func(what string) int { return strings.Count(log.String(), what) }

	// The folder disappears: nothing can be written any more. The failure
	// lasts for minutes and is reported once.
	if err := os.RemoveAll(d.Path("")); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 3; i++ {
		c.advance(2 * time.Minute)
		seen()
	}
	if count(failed) != 1 || count(again) != 0 {
		t.Fatalf("after three failed writes the log has %d reports of the failure and %d of its end, want 1 and 0:\n%s", count(failed), count(again), log.String())
	}
	if !strings.Contains(log.String(), "level=WARN") {
		t.Fatalf("the failure is not reported as a warning:\n%s", log.String())
	}

	// The folder is back. For a minute after the failure nothing is tried:
	// a write would bring the list back with it.
	if err := os.Mkdir(d.Path(""), 0o700); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 5; i++ {
		c.advance(10 * time.Second)
		seen()
	}
	if _, err := os.Stat(d.Path(devicesFile)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("a write was tried again within a minute of the one that failed (stat: %v)", err)
	}

	// A minute after the failure the write is tried, works, and that is
	// reported once too.
	c.advance(10 * time.Second)
	seen()
	again2, err := LoadDevices(d, c.now)
	if err != nil {
		t.Fatalf("the list was not written a minute after the failure: %v", err)
	}
	if got := again2.List(); len(got) != 1 || !got[0].LastSeenAt.Equal(c.now()) {
		t.Fatalf("the list on disk is %+v, want the device with the current last-seen time", got)
	}
	c.advance(2 * time.Minute)
	seen()
	if count(failed) != 1 || count(again) != 1 {
		t.Fatalf("the log has %d reports of the failure and %d of its end, want 1 and 1:\n%s", count(failed), count(again), log.String())
	}

	// A second failure later on is a new one, and is reported.
	if err := os.RemoveAll(d.Path("")); err != nil {
		t.Fatal(err)
	}
	c.advance(2 * time.Minute)
	seen()
	if count(failed) != 2 {
		t.Fatalf("a later failure was not reported: the log has %d reports, want 2:\n%s", count(failed), log.String())
	}
}

func TestAClockSetBackDoesNotStretchTheWaitAfterAFailedWrite(t *testing.T) {
	d := openTemp(t)
	c := newClock()
	s, _ := LoadDevices(d, c.now)
	_, token, err := s.Add("phone", RoleFull)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.RemoveAll(d.Path("")); err != nil {
		t.Fatal(err)
	}
	c.advance(2 * time.Minute)
	s.Authenticate(token) // fails, and is not tried again for a minute
	if s.lastSeenFailed.IsZero() {
		t.Fatal("the write worked although the folder is gone: nothing is tested here")
	}
	if err := os.Mkdir(d.Path(""), 0o700); err != nil {
		t.Fatal(err)
	}
	// The clock is set back by a day. The last-seen time on disk is then in
	// the future, so nothing would be due for a day: the test only asks that
	// the wait after the failure is not what holds a write back. A removal
	// writes the list whatever the clock says.
	c.advance(-24 * time.Hour)
	if !s.lastSeenDueLocked(c.now()) {
		t.Fatal("after the clock was set back, the wait after a failed write still holds")
	}
}

func TestWithoutALogAFailedLastSeenWriteIsStillQuietAndHarmless(t *testing.T) {
	d := openTemp(t)
	c := newClock()
	s, _ := LoadDevices(d, c.now)
	_, token, err := s.Add("phone", RoleFull)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.RemoveAll(d.Path("")); err != nil {
		t.Fatal(err)
	}
	c.advance(2 * time.Minute)
	if _, ok := s.Authenticate(token); !ok {
		t.Fatal("the device stopped working although only a write failed")
	}
}
