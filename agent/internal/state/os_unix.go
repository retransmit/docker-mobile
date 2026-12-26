//go:build unix

package state

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"syscall"
)

// checkOwner refuses a folder that belongs to someone other than the user
// the agent runs as. info is what Stat says about the folder at path.
func checkOwner(path string, info fs.FileInfo) error {
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return fmt.Errorf("state folder %s: the system does not say who it belongs to", path)
	}
	return sameUser(path, stat.Uid, uint32(os.Geteuid()))
}

// othersCanWrite reports whether the mode of a folder lets its group or
// everyone else write to it.
func othersCanWrite(info fs.FileInfo) bool {
	return info.Mode().Perm()&0o022 != 0
}

// checkEntries refuses a state folder in which something has one of the
// agent's names and is not the agent's own: a link, a file of another user,
// or a file that its group or others can write. The agent makes none of
// these. What it writes belongs to its user and is closed to everyone else.
// A folder named lost+found is left out, as everywhere.
//
// Nothing is changed here.
func checkEntries(path string, entries []fs.DirEntry) error {
	user := uint32(os.Geteuid())
	for _, e := range entries {
		if isLostAndFound(e) {
			continue
		}
		// Lstat, not Stat: a link is judged as the link it is.
		info, err := os.Lstat(filepath.Join(path, e.Name()))
		if errors.Is(err, fs.ErrNotExist) {
			// Gone since the folder was listed. An agent that is running on
			// the folder replaces its files by way of temporary ones, and
			// this one is told so a moment later, when it asks for the
			// folder's lock. Nothing is left here to judge.
			continue
		}
		if errors.Is(err, fs.ErrPermission) {
			// The folder could be listed and nothing in it looked at: its
			// owner lacks x on it, as after chmod -R 600.
			return fmt.Errorf("state folder %s: %w: the user the agent runs as needs the x permission on the folder, which mode 0700 gives", path, err)
		}
		if err != nil {
			return fmt.Errorf("state folder %s: %w", path, err)
		}
		if why := notTheAgents(info, user); why != "" {
			return fmt.Errorf("state folder %s: %q in it %s, so it cannot be trusted: remove it if it is not the agent's, or set AGENT_DATA to a folder that does not exist yet", path, e.Name(), why)
		}
	}
	return nil
}

// notTheAgents says why an entry of the state folder cannot be one that the
// agent made, running as user, and says nothing when it can be. info is what
// Lstat says about the entry.
func notTheAgents(info fs.FileInfo, user uint32) string {
	stat, ok := info.Sys().(*syscall.Stat_t)
	switch {
	case info.Mode()&fs.ModeSymlink != 0:
		return "is a link"
	case !ok:
		return "has no owner that the system tells"
	case stat.Uid != user:
		return fmt.Sprintf("belongs to another user (uid %d, and the agent runs as uid %d)", stat.Uid, user)
	case info.Mode().Perm()&0o022 != 0:
		return fmt.Sprintf("can be written by other users (mode %04o)", info.Mode().Perm())
	}
	return ""
}

// whoCouldWrite names who, besides its owner, may write to a folder that
// othersCanWrite. It is for a person who has to judge whether any of them
// did.
func whoCouldWrite(info fs.FileInfo) string {
	if info.Mode().Perm()&0o002 != 0 {
		return "every user of this machine"
	}
	if stat, ok := info.Sys().(*syscall.Stat_t); ok {
		return fmt.Sprintf("the members of its group, id %d", stat.Gid)
	}
	return "the members of its group"
}
