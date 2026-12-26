//go:build unix

package state

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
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

// spoil does something to a folder made by folderWith that makes one of its
// files not the agent's own, and says whether it could be done at all.
type spoil func(t *testing.T, path string) bool

// What the tests below do to a folder. Each leaves the names as they are.
var (
	writableForItsGroup spoil = func(t *testing.T, path string) bool {
		if err := os.Chmod(filepath.Join(path, "devices.json"), 0o660); err != nil {
			t.Fatal(err)
		}
		return true
	}
	writableForEveryone spoil = func(t *testing.T, path string) bool {
		if err := os.Chmod(filepath.Join(path, "devices.json"), 0o602); err != nil {
			t.Fatal(err)
		}
		return true
	}
	// Only root can give a file away. As anyone else this is left out, and
	// the test says so; notTheAgents has a test that needs no root.
	ofAnotherUser spoil = func(t *testing.T, path string) bool {
		return os.Lchown(filepath.Join(path, "devices.json"), 12345, -1) == nil
	}
	aLink spoil = func(t *testing.T, path string) bool {
		if err := os.Remove(filepath.Join(path, "tls.crt")); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink("devices.json", filepath.Join(path, "tls.crt")); err != nil {
			t.Fatal(err)
		}
		return true
	}
)

func TestTheRefusalOffersChmodOnlyForAFolderThatHoldsNothingButTheAgentsFiles(t *testing.T) {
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
		{[]string{"devices.json", "tls.key"}, writableForEveryone, false},
		{[]string{"devices.json", "tls.key"}, ofAnotherUser, false},
		{[]string{"devices.json", "tls.crt"}, aLink, false},
	} {
		path := folderWith(t, c.holds...)
		if c.spoil != nil && !c.spoil(t, path) {
			t.Logf("holding %v: one case is left out, it needs root to set up", c.holds)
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
		hint := "chmod go-w '" + path + "'"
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
		if !c.chmod {
			continue
		}
		// The offer says who could have written to the folder, for the
		// person who has to judge whether any of them did.
		group := statFolder(t, path).Sys().(*syscall.Stat_t).Gid
		if who := fmt.Sprintf("nobody who could (the members of its group, id %d) has put or moved anything in it", group); !strings.Contains(err.Error(), who) {
			t.Errorf("holding %v: the error does not say %q: %v", c.holds, who, err)
		}
		// Doing what the error offers is enough.
		if err := os.Chmod(path, 0o750|os.ModeSetgid); err != nil {
			t.Fatal(err)
		}
		if _, err := Open(path); err != nil {
			t.Errorf("holding %v: refused after chmod go-w: %v", c.holds, err)
		}
	}
}

func TestTheOfferNamesEveryUserForAFolderThatAnyoneCouldWriteTo(t *testing.T) {
	path := folderWith(t, "devices.json")
	if err := os.Chmod(path, 0o777); err != nil {
		t.Fatal(err)
	}
	_, err := Open(path)
	if err == nil || !strings.Contains(err.Error(), "nobody who could (every user of this machine) has put or moved anything in it") {
		t.Fatalf("err = %v, want one that says that every user of this machine could have written to the folder", err)
	}
}

func TestTheCommandOfTheOfferCanBePastedIntoAShell(t *testing.T) {
	// The folder is named the way a person may well name one, and is given
	// the way AGENT_DATA may well give it: not from the root.
	base := t.TempDir()
	const name = "it's $HOME `id`"
	if err := os.Mkdir(filepath.Join(base, name), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(base, name, "devices.json"), []byte("[]"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(filepath.Join(base, name), 0o770); err != nil {
		t.Fatal(err)
	}
	t.Chdir(base)
	_, err := Open(name)
	// In single quotes a shell takes everything as it is. The one quote in
	// the name ends them, stands for itself, and opens them again.
	want := "chmod go-w '" + filepath.Join(base, "it") + `'\''s $HOME ` + "`id`'"
	if err == nil || !strings.HasSuffix(err.Error(), want) {
		t.Fatalf("err = %v, want one that ends with the command %s", err, want)
	}
}

func TestWhatGetsIntoAFolderAfterTheOfferIsRefusedOnceItIsClosed(t *testing.T) {
	for name, spoil := range map[string]spoil{
		"a link under one of the agent's names":          aLink,
		"a file that its group can write":                writableForItsGroup,
		"a file of another user, under the agent's name": ofAnotherUser,
	} {
		path := folderWith(t, "devices.json", "tls.crt")
		if err := os.Chmod(path, 0o770); err != nil {
			t.Fatal(err)
		}
		// The agent refuses the folder and offers to have it closed.
		if _, err := Open(path); err == nil || !strings.Contains(err.Error(), "chmod go-w") {
			t.Fatalf("%s: err = %v, want a refusal that offers chmod", name, err)
		}
		// Before anyone closes it, someone who can write to it does.
		if !spoil(t, path) {
			t.Logf("%s: left out, it needs root to set up", name)
			continue
		}
		// Then the folder is closed, as the agent offered.
		if err := os.Chmod(path, 0o750); err != nil {
			t.Fatal(err)
		}
		held, before := holds(t, path), statFolder(t, path)
		_, err := Open(path)
		if err == nil {
			t.Errorf("%s: the folder was taken with it in it", name)
			continue
		}
		if !strings.Contains(err.Error(), "cannot be trusted") {
			t.Errorf("%s: the folder was refused for something else: %v", name, err)
		}
		after := statFolder(t, path)
		if after.Mode() != before.Mode() || !after.ModTime().Equal(before.ModTime()) || strings.Join(holds(t, path), "\n") != strings.Join(held, "\n") {
			t.Errorf("%s: the refused folder was changed", name)
		}
	}
}

func TestOpenRefusesAFolderInWhichSomethingIsNotTheAgentsOwn(t *testing.T) {
	for name, c := range map[string]struct {
		spoil spoil
		says  string
	}{
		"a link":                            {aLink, `"tls.crt" in it is a link`},
		"a file that its group can write":   {writableForItsGroup, `"devices.json" in it can be written by other users (mode 0660)`},
		"a file that everyone can write":    {writableForEveryone, `"devices.json" in it can be written by other users (mode 0602)`},
		"a file that belongs to another id": {ofAnotherUser, `"devices.json" in it belongs to another user (uid 12345, and the agent runs as uid `},
	} {
		// Nobody but its owner can write to this folder now. Nothing says
		// that it was always so.
		path := folderWith(t, "devices.json", "tls.crt", "tls.key")
		if !c.spoil(t, path) {
			t.Logf("%s: left out, it needs root to set up", name)
			continue
		}
		// Setting the folder up may have moved its time. It goes back to
		// long ago, so that a write by Open would show.
		longAgo := time.Date(2001, 2, 3, 4, 5, 6, 0, time.UTC)
		if err := os.Chtimes(path, longAgo, longAgo); err != nil {
			t.Fatal(err)
		}
		held, before := holds(t, path), statFolder(t, path)
		_, err := Open(path)
		if err == nil {
			t.Errorf("%s: accepted", name)
			continue
		}
		for _, want := range []string{path, c.says, "so it cannot be trusted", "AGENT_DATA"} {
			if !strings.Contains(err.Error(), want) {
				t.Errorf("%s: the error does not say %s: %v", name, want, err)
			}
		}
		if strings.Contains(err.Error(), "\n") || strings.Contains(err.Error(), "chmod") {
			t.Errorf("%s: the error is more than one line, or offers a command: %q", name, err)
		}
		after := statFolder(t, path)
		if after.Mode() != before.Mode() || !after.ModTime().Equal(before.ModTime()) || strings.Join(holds(t, path), "\n") != strings.Join(held, "\n") {
			t.Errorf("%s: the refused folder was changed", name)
		}
	}
	// What the agent itself leaves behind passes: files of its user that
	// nobody else can write, whoever may read them.
	path := folderWith(t, "devices.json", "tls.crt", "tls.key", "agent.lock", "lost+found/")
	if err := os.Chmod(filepath.Join(path, "tls.crt"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := Open(path); err != nil {
		t.Fatalf("a folder that holds only the agent's own files was refused: %v", err)
	}
}

func TestNotTheAgentsTellsByOwnerLinkAndMode(t *testing.T) {
	dir := t.TempDir()
	file := filepath.Join(dir, "devices.json")
	if err := os.WriteFile(file, []byte("[]"), 0o600); err != nil {
		t.Fatal(err)
	}
	lstat := func(path string) os.FileInfo {
		t.Helper()
		info, err := os.Lstat(path)
		if err != nil {
			t.Fatal(err)
		}
		return info
	}
	me := uint32(os.Geteuid())
	if why := notTheAgents(lstat(file), me); why != "" {
		t.Errorf("a file of this user that nobody else can write: %q, want nothing", why)
	}
	// The same file, asked about for another user: no root is needed to
	// see that the owner is compared.
	if why, want := notTheAgents(lstat(file), me+1), fmt.Sprintf("belongs to another user (uid %d, and the agent runs as uid %d)", me, me+1); why != want {
		t.Errorf("a file of another user: %q, want %q", why, want)
	}
	for mode, want := range map[os.FileMode]string{
		0o644: "",
		0o640: "",
		0o620: "can be written by other users (mode 0620)",
		0o606: "can be written by other users (mode 0606)",
	} {
		if err := os.Chmod(file, mode); err != nil {
			t.Fatal(err)
		}
		if why := notTheAgents(lstat(file), me); why != want {
			t.Errorf("mode %04o: %q, want %q", mode, why, want)
		}
	}
	link := filepath.Join(dir, "tls.crt")
	if err := os.Symlink(file, link); err != nil {
		t.Fatal(err)
	}
	if why := notTheAgents(lstat(link), me); why != "is a link" {
		t.Errorf("a link: %q, want %q", why, "is a link")
	}
}

func TestAnEntryThatIsGoneWhenItIsLookedAtIsNotHeldAgainstTheFolder(t *testing.T) {
	// An agent that runs on the folder writes through a temporary file and
	// renames it. A second agent that is started meanwhile lists the folder,
	// and may find the temporary file gone when it looks at it. That agent is
	// to be told that another one is running, which the lock tells it next,
	// and not that the folder cannot be read.
	path := folderWith(t, "devices.json", ".devices.json.123456")
	entries, err := os.ReadDir(path)
	if err != nil || len(entries) != 2 {
		t.Fatalf("entries = %v, err = %v, want the two files", entries, err)
	}
	if err := os.Remove(filepath.Join(path, ".devices.json.123456")); err != nil {
		t.Fatal(err)
	}
	if err := checkEntries(path, entries); err != nil {
		t.Fatalf("a file that was gone when it was looked at refused the folder: %v", err)
	}
	// What is still there is judged as ever.
	if err := os.Chmod(filepath.Join(path, "devices.json"), 0o660); err != nil {
		t.Fatal(err)
	}
	if err := checkEntries(path, entries); err == nil || !strings.Contains(err.Error(), `"devices.json" in it can be written by other users`) {
		t.Fatalf("err = %v, want the device list refused for its mode", err)
	}
}

func TestAFolderItsOwnerMayNotEnterIsRefusedWithWhatHelps(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state")
	if err := os.Mkdir(path, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(path, "devices.json"), []byte("{}"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, 0o600); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(path, 0o700) })
	_, err := Open(path)
	if os.Geteuid() == 0 {
		t.Skip("root enters a folder whatever its mode says")
	}
	if err == nil || !strings.Contains(err.Error(), "needs the x permission on the folder") {
		t.Fatalf("err = %v, want one that says what is missing", err)
	}
}
