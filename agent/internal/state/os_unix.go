//go:build unix

package state

import (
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

// madeByThisUser reports whether every entry of the folder at path belongs
// to the user the agent runs as and cannot be written by anyone else, the
// way the agent leaves its files. Another user cannot make such a file: what
// they put into the folder belongs to them. A folder named lost+found is
// left out, as everywhere.
func madeByThisUser(path string, entries []fs.DirEntry) bool {
	me := uint32(os.Geteuid())
	for _, e := range entries {
		if isLostAndFound(e) {
			continue
		}
		// Lstat, not Stat: a link is judged by who made the link.
		info, err := os.Lstat(filepath.Join(path, e.Name()))
		if err != nil {
			return false
		}
		stat, ok := info.Sys().(*syscall.Stat_t)
		if !ok || stat.Uid != me || info.Mode()&fs.ModeSymlink != 0 || info.Mode().Perm()&0o022 != 0 {
			return false
		}
	}
	return true
}
