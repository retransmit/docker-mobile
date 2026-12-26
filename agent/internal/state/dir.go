// Package state keeps what the agent must remember between runs: the folder
// it owns and the list of paired devices.
package state

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
)

// Dir is the state folder. Only the user the agent runs as may enter it.
type Dir struct{ path string }

// probePrefix is how the name of a probe begins: the empty file that Open
// makes and removes again to find out whether the folder takes a file. A
// random part follows it, so every call tries the folder with a file of its
// own. An agent that is already running on the folder loses nothing by that,
// and two agents that are started in the same moment do not get at each
// other's file.
const probePrefix = "probe."

// ownFiles are the names of the files the agent keeps in its state folder,
// each with who writes it. A folder that was there before Open may hold
// these and probes, and nothing else. The other packages cannot be asked for
// their names, because they import this one: a file that gets another name
// there needs it here as well.
var ownFiles = []string{
	devicesFile,  // the paired devices: this package
	"tls.key",    // the key of the agent's certificate: package tlsid
	"tls.crt",    // the certificate: package tlsid
	"admin.sock", // the socket the command line talks to: package admin
	"agent.lock", // the lock that keeps a second agent off the folder: package admin
}

// Open returns the state folder at path, which must be the agent's own. The
// path is cleaned first, so that nothing is made on a detour through ".." to
// a folder that is then refused.
//
// A folder that is not there is created with mode 0700.
//
// A folder that is there must belong to the user the agent runs as. What it
// may hold depends on who could write to it:
//
//   - Neither its group nor others could: it may hold the agent's own files
//     and nothing else. A file is the agent's own by its name (see isOwn) and
//     by what the system says about it (see checkEntries): it belongs to the
//     agent's user, is no link, and cannot be written by anyone else. The
//     folder may have been open to others before, and what they made in it
//     under one of the agent's names is not taken for the agent's.
//   - Its group or others could: whatever is in it, someone else may have put
//     there, a device list or a key included. It must be empty, a folder
//     named lost+found aside. It is then made private and looked at again,
//     and it must still be empty.
//
// A folder that fails one of these checks is refused and left exactly as it
// was. The one exception is a folder that others could write to and that was
// empty at the first look only: it has been made private by the second, and
// stays so.
//
// On Windows neither the owner nor the mode is looked at, only what the
// folder holds.
//
// A folder that passes is given mode 0700. Last, an empty file is made in it
// and removed again, and a folder that takes none is refused. Whether a
// file's content can be stored is not tried: an agent has to start on a full
// disk as well, and pairing and revoking say so when they cannot write.
func Open(path string) (*Dir, error) {
	if path == "" {
		return nil, errors.New("state folder path is empty")
	}
	path = filepath.Clean(path)
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return nil, fmt.Errorf("state folder %s: %w", path, err)
	}
	// Mkdir says whether the folder is new, and not a look beforehand: a
	// folder that someone else makes in this very moment is then checked like
	// any other that was there. When Mkdir fails and nothing is at the path,
	// its error is the one to report.
	if mkdirErr := os.Mkdir(path, 0o700); mkdirErr != nil {
		info, err := os.Stat(path)
		if err != nil {
			return nil, fmt.Errorf("state folder %s: %w", path, mkdirErr)
		}
		if err := checkExisting(path, info); err != nil {
			return nil, err
		}
		if othersCanWrite(info) {
			// checkExisting found the folder empty, and others could write to
			// it until now. It is closed first and then looked at again: what
			// got into it in between is not the agent's either.
			if err := os.Chmod(path, 0o700); err != nil {
				return nil, fmt.Errorf("state folder %s: %w", path, err)
			}
			if err := checkStillEmpty(path); err != nil {
				return nil, err
			}
		}
	}
	if err := os.Chmod(path, 0o700); err != nil {
		return nil, fmt.Errorf("state folder %s: %w", path, err)
	}
	d := &Dir{path: path}
	if err := d.probe(); err != nil {
		return nil, err
	}
	return d, nil
}

// probe finds out whether a file can be made in the folder: it makes an
// empty one and removes it again.
func (d *Dir) probe() error {
	probe, err := os.CreateTemp(d.path, probePrefix+"*")
	if err != nil {
		return fmt.Errorf("state folder %s is not writable: %w", d.path, err)
	}
	probe.Close()
	os.Remove(probe.Name())
	return nil
}

// checkExisting decides whether what was at path before Open may be the
// state folder. info is what Stat says about it. Nothing is changed here.
//
// For a folder that others could write to, a nil error means that it was
// empty at this look; the caller closes it and looks again.
func checkExisting(path string, info fs.FileInfo) error {
	if !info.IsDir() {
		return fmt.Errorf("state folder %s is not a folder", path)
	}
	if err := checkOwner(path, info); err != nil {
		return err
	}
	entries, err := os.ReadDir(path)
	if err != nil {
		return fmt.Errorf("state folder %s: %w", path, err)
	}
	if othersCanWrite(info) {
		if e := firstEntry(entries); e != nil {
			advice := "empty the folder, or set AGENT_DATA to one that does not exist yet"
			if hint := closeHint(path, info, entries); hint != "" {
				advice += "; " + hint
			}
			return fmt.Errorf("state folder %s: other users could write to it (mode %04o), so what it holds cannot be trusted (%q is in it): %s", path, info.Mode().Perm(), e.Name(), advice)
		}
		return nil
	}
	for _, e := range entries {
		if !isOwn(e) {
			return fmt.Errorf("state folder %s holds other files (%q is one): the agent needs a folder of its own, set AGENT_DATA to one that is empty or does not exist yet", path, e.Name())
		}
	}
	// The names are the agent's. Whether the files are is asked of the
	// system, at every start: nobody else can write to the folder now, and
	// nothing says that it was always so.
	return checkEntries(path, entries)
}

// closeHint returns the words that offer to take the write permission away
// from a folder that others could write to, or nothing where they must not
// be offered.
//
// They are offered only for a folder that would be taken as it is once it is
// closed: every entry has one of the agent's names and passes checkEntries.
// Should that change before the folder is closed, the next start refuses it
// for what is in it then, because the same checks are made there. They show
// that nobody else made what is in the folder. They cannot show that nobody
// moved or removed something in it: an older device list of the agent's own
// that is put back under its name looks like the list. Whether that could
// have happened only the person who runs the agent can judge, so the words
// say who could have done it.
//
// The command is one to paste into a shell as root: the path is made a full
// one and quoted for a shell.
func closeHint(path string, info fs.FileInfo, entries []fs.DirEntry) string {
	if !allOwn(entries) || checkEntries(path, entries) != nil {
		return ""
	}
	full, err := filepath.Abs(path)
	if err != nil {
		return ""
	}
	return fmt.Sprintf("if you are sure that nobody who could (%s) has put or moved anything in it, taking the write permission away is enough: chmod go-w %s", whoCouldWrite(info), shellQuote(full))
}

// shellQuote writes s the way a shell reads as one word, whatever is in it.
func shellQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

// checkStillEmpty looks a second time at a folder that others could write
// to, once it has been made private. It was empty at the first look, and
// what is in it now was put there before it was closed.
func checkStillEmpty(path string) error {
	entries, err := os.ReadDir(path)
	if err != nil {
		return fmt.Errorf("state folder %s: %w", path, err)
	}
	if e := firstEntry(entries); e != nil {
		return fmt.Errorf("state folder %s: other users could write to it, and %q was put into it while the agent was taking it: empty the folder, or set AGENT_DATA to one that does not exist yet", path, e.Name())
	}
	return nil
}

// firstEntry returns the first entry that keeps a folder from being empty,
// or nil: every entry does but a folder named lost+found.
func firstEntry(entries []fs.DirEntry) fs.DirEntry {
	for _, e := range entries {
		if !isLostAndFound(e) {
			return e
		}
	}
	return nil
}

// isLostAndFound reports whether an entry is the folder that a freshly
// formatted disk comes with when it is mounted at the path.
func isLostAndFound(e fs.DirEntry) bool { return e.Name() == "lost+found" && e.IsDir() }

// sameUser refuses a folder whose owner is not the user the agent runs as:
// owner is the user id the folder belongs to, user the effective one of the
// agent. Whoever owns the folder can replace what is in it, the device list
// and the key included.
func sameUser(path string, owner, user uint32) error {
	if owner != user {
		return fmt.Errorf("state folder %s belongs to another user (uid %d, and the agent runs as uid %d): run the agent as that user, or set AGENT_DATA to a folder of the agent's own", path, owner, user)
	}
	return nil
}

// isOwn reports whether an entry of the state folder is the agent's own: one
// of ownFiles, a temporary file that WriteFile made for one of them, or a
// probe. An agent may be writing such a file right now, or have left it
// behind when it died. A folder named lost+found passes as well.
func isOwn(e fs.DirEntry) bool {
	if isLostAndFound(e) {
		return true
	}
	name := e.Name()
	for _, own := range ownFiles {
		if name == own || begins(name, tempPrefix(own)) {
			return true
		}
	}
	return begins(name, probePrefix)
}

// allOwn reports whether every entry is one the agent keeps in its folder.
func allOwn(entries []fs.DirEntry) bool {
	for _, e := range entries {
		if !isOwn(e) {
			return false
		}
	}
	return true
}

// begins reports whether name starts with prefix and goes on after it.
func begins(name, prefix string) bool {
	return len(name) > len(prefix) && strings.HasPrefix(name, prefix)
}

// tempPrefix is how the name of the temporary file begins that WriteFile
// makes on the way to name. A random part follows it.
func tempPrefix(name string) string { return "." + name + "." }

// Path returns the full path of a file in the folder.
func (d *Dir) Path(name string) string { return filepath.Join(d.path, name) }

// ReadFile reads a file from the folder.
func (d *Dir) ReadFile(name string) ([]byte, error) { return os.ReadFile(d.Path(name)) }

// WriteFile replaces a file atomically: the data goes to a temporary file in
// the same folder (mode 0600), is synced, then renamed over the target, and
// the folder is synced so the rename survives a power cut. When only that
// last step fails the target has already been replaced: the error then means
// "replaced, but not known to be durable".
func (d *Dir) WriteFile(name string, data []byte) error {
	tmp, err := os.CreateTemp(d.path, tempPrefix(name)+"*")
	if err != nil {
		return fmt.Errorf("write %s: %w", name, err)
	}
	tmpName := tmp.Name()
	fail := func(err error) error {
		tmp.Close()
		os.Remove(tmpName)
		return fmt.Errorf("write %s: %w", name, err)
	}
	if err := tmp.Chmod(0o600); err != nil {
		return fail(err)
	}
	if _, err := tmp.Write(data); err != nil {
		return fail(err)
	}
	if err := tmp.Sync(); err != nil {
		return fail(err)
	}
	if err := tmp.Close(); err != nil {
		os.Remove(tmpName)
		return fmt.Errorf("write %s: %w", name, err)
	}
	if err := os.Rename(tmpName, d.Path(name)); err != nil {
		os.Remove(tmpName)
		return fmt.Errorf("write %s: %w", name, err)
	}
	if err := syncDir(d.path); err != nil {
		return fmt.Errorf("write %s: %w", name, err)
	}
	return nil
}

// syncDir makes a rename inside the folder durable. Windows cannot sync a
// folder and a few file systems refuse to (EINVAL); both are left alone.
func syncDir(path string) error {
	if runtime.GOOS == "windows" {
		return nil
	}
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	err = f.Sync()
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if errors.Is(err, syscall.EINVAL) {
		return nil
	}
	return err
}
