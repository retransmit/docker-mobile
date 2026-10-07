//go:build unix

package state

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
)

func TestAFolderOfAnotherUserIsRefusedBeforeItIsLookedInto(t *testing.T) {
	// The root folder belongs to root, and it holds a good deal that is not
	// the agent's. It is only looked at here: checkExisting changes nothing.
	const root = "/"
	info, err := os.Stat(root)
	if err != nil {
		t.Fatal(err)
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok || stat.Uid == uint32(os.Geteuid()) {
		t.Skip("needs a folder of another user, and the root folder belongs to the user who runs the test")
	}
	err = checkExisting(root, info)
	if err == nil {
		t.Fatal("the root folder was taken for the agent's own")
	}
	if !strings.Contains(err.Error(), "another user") {
		t.Fatalf("the root folder was refused for something other than its owner: %v", err)
	}

	// A folder of the user who runs the test passes.
	mine := t.TempDir()
	if info, err = os.Stat(mine); err != nil {
		t.Fatal(err)
	}
	if err := checkExisting(mine, info); err != nil {
		t.Fatalf("a folder of the user who runs the test was refused: %v", err)
	}
}

func TestOpenTrustsWhatAFolderHoldsOnlyIfOthersCouldNotWriteToIt(t *testing.T) {
	for _, c := range []struct {
		mode    os.FileMode
		trusted bool
	}{
		{0o755, true},
		{0o750, true},
		{0o700, true},
		{0o777, false},
		{0o775, false}, // the group could write
		{0o757, false}, // everyone else could
		{0o770, false},
		{0o777 | os.ModeSticky, false}, // as /tmp is
	} {
		// A device list: what an agent leaves in its folder, and what someone
		// else puts there to be taken for a paired phone.
		path := folderWith(t, "devices.json")
		if err := os.Chmod(path, c.mode); err != nil {
			t.Fatal(err)
		}
		held, before := holds(t, path), statFolder(t, path)
		_, err := Open(path)
		after := statFolder(t, path)
		if c.trusted {
			if err != nil {
				t.Errorf("%v: a folder that only its owner could write to was refused: %v", before.Mode(), err)
			} else if after.Mode().Perm() != 0o700 {
				t.Errorf("%v: the mode is %v afterwards, want 0700", before.Mode(), after.Mode().Perm())
			}
			continue
		}
		if err == nil {
			t.Errorf("%v: a folder that others could write to was accepted with the device list in it", before.Mode())
			continue
		}
		for _, want := range []string{path, "other users could write", `"devices.json"`, "empty the folder", "AGENT_DATA"} {
			if !strings.Contains(err.Error(), want) {
				t.Errorf("%v: the error does not say %s: %v", before.Mode(), want, err)
			}
		}
		if strings.Contains(err.Error(), "\n") {
			t.Errorf("%v: the error is more than one line: %q", before.Mode(), err)
		}
		// The folder is as it was: its mode, what it holds, and when it was
		// last written to.
		if after.Mode() != before.Mode() {
			t.Errorf("the mode of the refused folder is now %v, it was %v", after.Mode(), before.Mode())
		}
		if now := holds(t, path); strings.Join(now, "\n") != strings.Join(held, "\n") {
			t.Errorf("%v: the refused folder holds %v, it held %v", before.Mode(), now, held)
		}
		if got, err := os.ReadFile(filepath.Join(path, "devices.json")); err != nil || string(got) != "devices.json" {
			t.Errorf("%v: the device list in the refused folder was changed: %q, %v", before.Mode(), got, err)
		}
		if !after.ModTime().Equal(before.ModTime()) {
			t.Errorf("%v: something was written into the refused folder", before.Mode())
		}
	}
}

func TestOpenTakesAnEmptyFolderThatOthersCouldWriteToAndMakesItPrivate(t *testing.T) {
	for _, c := range []struct {
		mode  os.FileMode
		holds []string
	}{
		{0o777, nil},
		{0o775, nil},
		{0o777 | os.ModeSticky, nil},
		// What a freshly formatted disk comes with does not count.
		{0o777, []string{"lost+found/"}},
	} {
		path := folderWith(t, c.holds...)
		if err := os.Chmod(path, c.mode); err != nil {
			t.Fatal(err)
		}
		held, before := holds(t, path), statFolder(t, path)
		if _, err := Open(path); err != nil {
			t.Errorf("%v, holding %v: refused: %v", before.Mode(), held, err)
			continue
		}
		if after := statFolder(t, path); after.Mode().Perm() != 0o700 || after.Mode()&os.ModeSticky != 0 {
			t.Errorf("%v: the mode is %v afterwards, want drwx------", before.Mode(), after.Mode())
		}
		if now := holds(t, path); strings.Join(now, "\n") != strings.Join(held, "\n") {
			t.Errorf("%v: the folder holds %v afterwards, it held %v", before.Mode(), now, held)
		}
	}
}

func TestTheRefusalOffersChmodOnlyForAFolderThatHoldsNothingButTheAgentsFiles(t *testing.T) {
	// spoil is done to the folder before it is opened up, and says whether
	// it could be done at all.
	type spoil func(t *testing.T, path string) bool
	writableForItsGroup := func(t *testing.T, path string) bool {
		if err := os.Chmod(filepath.Join(path, "devices.json"), 0o660); err != nil {
			t.Fatal(err)
		}
		return true
	}
	ofAnotherUser := func(t *testing.T, path string) bool {
		// Only root can give a file away. As anyone else this case is left
		// out; it runs where the tests run as root.
		return os.Lchown(filepath.Join(path, "devices.json"), 12345, -1) == nil
	}
	aLink := func(t *testing.T, path string) bool {
		if err := os.Remove(filepath.Join(path, "tls.crt")); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink("devices.json", filepath.Join(path, "tls.crt")); err != nil {
			t.Fatal(err)
		}
		return true
	}
	for _, c := range []struct {
		holds []string
		spoil spoil
		chmod bool
	}{
		{[]string{"devices.json"}, nil, true},
		{[]string{"devices.json", "tls.key", "tls.crt", "agent.lock"}, nil, true},
		{[]string{"devices.json", "lost+found/"}, nil, true},
		{[]string{"notes.txt"}, nil, false},
		{[]string{"devices.json", "notes.txt"}, nil, false},
		// The right names are not enough: a file that someone else made, or
		// could have changed, is not the agent's.
		{[]string{"devices.json", "tls.key"}, writableForItsGroup, false},
		{[]string{"devices.json", "tls.key"}, ofAnotherUser, false},
		{[]string{"devices.json", "tls.crt"}, aLink, false},
	} {
		path := folderWith(t, c.holds...)
		for _, name := range c.holds {
			if !strings.HasSuffix(name, "/") {
				// As the agent leaves its files, whatever the umask of the
				// test made of them.
				if err := os.Chmod(filepath.Join(path, name), 0o600); err != nil {
					t.Fatal(err)
				}
			}
		}
		if c.spoil != nil && !c.spoil(t, path) {
			continue
		}
		// What a volume mounted for a group looks like: the group may write,
		// and new files take its group.
		if err := os.Chmod(path, 0o770|os.ModeSetgid); err != nil {
			t.Fatal(err)
		}
		_, err := Open(path)
		if err == nil {
			t.Errorf("holding %v: a folder that its group could write to was accepted", c.holds)
			continue
		}
		hint := "chmod go-w " + strconv.Quote(path)
		if got := strings.Contains(err.Error(), hint); got != c.chmod {
			t.Errorf("holding %v: the error offers chmod: %v, want %v: %v", c.holds, got, c.chmod, err)
		}
		for _, want := range []string{"other users could write", "empty the folder", "AGENT_DATA"} {
			if !strings.Contains(err.Error(), want) {
				t.Errorf("holding %v: the error does not say %q: %v", c.holds, want, err)
			}
		}
		if strings.Contains(err.Error(), "\n") {
			t.Errorf("holding %v: the error is more than one line: %q", c.holds, err)
		}
		// Doing what the error offers is enough.
		if !c.chmod {
			continue
		}
		if err := os.Chmod(path, 0o750|os.ModeSetgid); err != nil {
			t.Fatal(err)
		}
		if _, err := Open(path); err != nil {
			t.Errorf("holding %v: refused after chmod go-w: %v", c.holds, err)
		}
	}
}
