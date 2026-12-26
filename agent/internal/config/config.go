// Package config loads the agent's runtime configuration from the environment.
package config

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"unicode"

	"github.com/retransmit/docker-mobile/agent/internal/state"
)

const (
	// MinLegacyToken is the shortest shared token the agent accepts.
	MinLegacyToken = 16
	// WeakLegacyToken is the length below which the agent warns.
	WeakLegacyToken = 32

	// maxTokenFile is the most that is read of the file AGENT_TOKEN_FILE
	// names. A token is one line; a file larger than this is some other
	// file, named by mistake.
	maxTokenFile = 4096

	defaultTLSListen   = ":8443"
	defaultPlainListen = ":8080"
	defaultDockerHost  = "unix:///var/run/docker.sock"
	defaultDataDir     = "/var/lib/docker-mobile-agent"
)

// Config is everything the agent reads from its environment.
type Config struct {
	ListenAddr string
	DockerHost string
	DataDir    string
	// Advertise is where phones reach the agent, for pairing codes.
	Advertise Advertise
	// InsecureHTTP serves plain HTTP, for use behind a proxy that does TLS.
	InsecureHTTP bool
	// LegacyToken is the shared token, from AGENT_TOKEN or from the file that
	// AGENT_TOKEN_FILE names; empty when neither is set.
	LegacyToken string
	// LegacyTokenFrom names where LegacyToken comes from, the way a message
	// speaks of it: "AGENT_TOKEN" or "the token in AGENT_TOKEN_FILE". It is
	// empty when there is no shared token.
	LegacyTokenFrom string
	// LegacyTokenOpen says that others than its owner may write the file
	// the token came from. It is always false on Windows, which has no such
	// permissions.
	LegacyTokenOpen bool
	// Name is how the agent calls itself in pairing codes (AGENT_NAME);
	// empty means the host name.
	Name string
}

// Load builds a Config from getenv. insecureFlag is the --insecure-http
// flag; AGENT_INSECURE_HTTP=1 means the same.
func Load(getenv func(string) string, insecureFlag bool) (Config, error) {
	addr, listenPort, insecure, err := listen(getenv, insecureFlag)
	if err != nil {
		return Config{}, err
	}
	cfg := Config{
		ListenAddr:   addr,
		DockerHost:   getenv("DOCKER_HOST"),
		InsecureHTTP: insecure,
		Name:         strings.TrimSpace(getenv("AGENT_NAME")),
	}
	if cfg.DockerHost == "" {
		cfg.DockerHost = defaultDockerHost
	}
	cfg.DataDir = DataDir(getenv)
	cfg.LegacyToken, cfg.LegacyTokenFrom, cfg.LegacyTokenOpen, err = legacyToken(getenv)
	if err != nil {
		return Config{}, err
	}
	cfg.Advertise, err = ParseAdvertise(getenv("AGENT_ADVERTISE"), cfg.InsecureHTTP, listenPort)
	if err != nil {
		return Config{}, err
	}
	return cfg, nil
}

// Listen returns the address the agent listens on and whether it serves
// plain HTTP. It is for a command that only has to find the agent on this
// machine, such as the health check: nothing else of the configuration is
// read, and in particular not the shared token.
func Listen(getenv func(string) string, insecureFlag bool) (addr string, insecure bool, err error) {
	addr, _, insecure, err = listen(getenv, insecureFlag)
	return addr, insecure, err
}

func listen(getenv func(string) string, insecureFlag bool) (addr, port string, insecure bool, err error) {
	insecureEnv, err := onOff("AGENT_INSECURE_HTTP", getenv("AGENT_INSECURE_HTTP"))
	if err != nil {
		return "", "", false, err
	}
	insecure = insecureFlag || insecureEnv
	addr = getenv("AGENT_LISTEN")
	if addr == "" {
		addr = defaultTLSListen
		if insecure {
			addr = defaultPlainListen
		}
	}
	_, port, err = net.SplitHostPort(addr)
	if err != nil {
		return "", "", false, fmt.Errorf("AGENT_LISTEN %q is not host:port: %v", addr, err)
	}
	return addr, port, insecure, nil
}

// DataDir returns the state folder alone, for commands that need nothing
// else from the configuration.
func DataDir(getenv func(string) string) string {
	if dir := getenv("AGENT_DATA"); dir != "" {
		return dir
	}
	return defaultDataDir
}

// legacyToken returns the shared token and the name for where it comes from.
// No token at all is fine. The token stands in AGENT_TOKEN, or in the file
// that AGENT_TOKEN_FILE names: whatever can look at the agent's environment,
// such as an inspect of its container, then finds the name of a file and not
// the token. Both settings together are refused, because which of the two
// was meant cannot be known.
//
// open says that the token came from a file that others than its owner may
// write.
func legacyToken(getenv func(string) string) (token, from string, open bool, err error) {
	token = getenv("AGENT_TOKEN")
	file := getenv("AGENT_TOKEN_FILE")
	switch {
	case token != "" && file != "":
		return "", "", false, errors.New("AGENT_TOKEN and AGENT_TOKEN_FILE are both set: use one of them")
	case file != "":
		from = "the token in AGENT_TOKEN_FILE"
		if token, open, err = readTokenFile(file); err != nil {
			return "", "", false, err
		}
	case token != "":
		from = "AGENT_TOKEN"
	default:
		return "", "", false, nil
	}
	if err := checkLegacyToken(token, from); err != nil {
		return "", "", false, err
	}
	return token, from, open, nil
}

// readTokenFile reads the shared token from the file at path. The line
// ending that an editor or echo leaves after the token is not part of it.
// open says that others than the file's owner may write it. The errors never
// say what is in the file, and name it only where that cannot be the token
// itself (see tokenFileError).
func readTokenFile(path string) (token string, open bool, err error) {
	// A value that is no full path is not repeated in the error. The
	// commonest mistake is to put the token itself here, and the error ends
	// up in a log.
	if !filepath.IsAbs(path) {
		return "", false, errors.New("AGENT_TOKEN_FILE must be the full path of the file that holds the token; if it holds the token itself, put that into a file and name the file here")
	}
	// An env file written on Windows leaves a carriage return at the end of
	// the value. Nothing would show it in the "not found" that follows.
	if strings.TrimSpace(path) != path || strings.IndexFunc(path, unicode.IsControl) >= 0 {
		return "", false, errors.New("AGENT_TOKEN_FILE ends with white space or has a control character in it, such as the carriage return of an env file written on Windows: take it out")
	}
	// Only a file is opened. A pipe or a device would keep the agent waiting
	// at its start, perhaps for ever.
	info, err := os.Stat(path)
	if err != nil {
		return "", false, tokenFileError(err)
	}
	if !info.Mode().IsRegular() {
		return "", false, fmt.Errorf("AGENT_TOKEN_FILE: %s is not a file", path)
	}
	f, err := os.Open(path)
	if err != nil {
		return "", false, tokenFileError(err)
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, maxTokenFile+1))
	if err != nil {
		return "", false, tokenFileError(err)
	}
	if len(data) > maxTokenFile {
		return "", false, fmt.Errorf("AGENT_TOKEN_FILE: %s is larger than %d bytes, and a token is one line: is it the right file?", path, maxTokenFile)
	}
	// Windows leaves its marks on a text file. PowerShell 5 writes UTF-16
	// with >, in which no token can be read. Some editors put a byte order
	// mark in front of UTF-8, which is no more part of the token than the
	// line ending is.
	if bytes.HasPrefix(data, []byte{0xFF, 0xFE}) || bytes.HasPrefix(data, []byte{0xFE, 0xFF}) {
		return "", false, fmt.Errorf("AGENT_TOKEN_FILE: %s is UTF-16 text, as Windows PowerShell writes it with >: write it as plain text instead (Set-Content -Encoding ascii)", path)
	}
	data = bytes.TrimPrefix(data, []byte{0xEF, 0xBB, 0xBF})
	token = strings.TrimRight(string(data), "\r\n")
	if token == "" {
		return "", false, fmt.Errorf("AGENT_TOKEN_FILE: %s is empty: put the token into it, or remove the setting and pair devices instead", path)
	}
	// Windows has no such permissions, and Go makes up a mode there.
	open = runtime.GOOS != "windows" && info.Mode().Perm()&0o022 != 0
	return token, open, nil
}

// tokenFileError names the setting in an error of the file system.
//
// The path is repeated only where the system found something on the way to
// it. A value that leads nowhere may be the token itself, put where the path
// belongs: one that happens to begin with a slash passes for a full path,
// and the error ends up in a log. Of such a value only what the system said
// about it is given.
//
// For a file the agent may not read the error also says what helps: an agent
// that was given none of root's privileges, as in the Compose files, gets at
// a file only if the permissions on the way let its user.
func tokenFileError(err error) error {
	var at *fs.PathError
	switch {
	case errors.Is(err, fs.ErrPermission):
		who := "the user the agent runs as"
		if id := os.Geteuid(); id >= 0 {
			who += fmt.Sprintf(" (id %d)", id)
		}
		return fmt.Errorf("AGENT_TOKEN_FILE: %w: %s must be let in by the permissions of the file and of the folders it lies in; give the file to that user with chown rather than open it to everyone", err, who)
	case errors.As(err, &at):
		return fmt.Errorf("AGENT_TOKEN_FILE names a file that cannot be used: %v", at.Err)
	}
	return errors.New("AGENT_TOKEN_FILE names a file that cannot be used")
}

// checkLegacyToken refuses a shared token that is too short, that could not
// match, or that would be taken for the token of a device. from names where
// the token comes from. The errors say what is wrong without the token and
// without its length: they end up in a log, and the authentication takes
// care that the length cannot be learned from outside.
func checkLegacyToken(token, from string) error {
	// A phone sends neither white space around its token nor a control
	// character in it, so no request would ever match such a token, with
	// nothing but a 401 to show for it. The usual cause is the carriage
	// return that an env file written on Windows leaves at the end of the
	// line. This comes before the length: the hidden character would count
	// toward it.
	wrong := ""
	switch {
	case strings.TrimLeftFunc(token, unicode.IsSpace) != token:
		wrong = "starts with white space"
	case strings.TrimRightFunc(token, unicode.IsSpace) != token:
		wrong = "ends with white space"
	case strings.IndexFunc(token, unicode.IsControl) >= 0:
		wrong = "contains a control character"
	}
	if wrong != "" {
		return fmt.Errorf("%s %s: a phone does not send that, so the token would never match; look for a stray space or a line ending in the value", from, wrong)
	}
	if len(token) < MinLegacyToken {
		return fmt.Errorf("%s is too short: use at least %d characters, or remove it and pair devices instead", from, MinLegacyToken)
	}
	if state.IsDeviceToken(token) {
		return fmt.Errorf("%s must not start with \"dm1.\": that prefix marks the tokens of paired devices", from)
	}
	return nil
}

// onOff reads a switch from the environment. No value is off; 1, true, yes
// and on are on; 0, false, no and off are off, in any case and with white
// space around them. Anything else is an error that names the variable and
// the value: a mistyped switch must not pass for off.
func onOff(name, value string) (bool, error) {
	switch strings.ToLower(strings.TrimSpace(value)) {
	case "", "0", "false", "no", "off":
		return false, nil
	case "1", "true", "yes", "on":
		return true, nil
	}
	return false, fmt.Errorf("%s %q is neither on nor off: use 1, true, yes or on, or 0, false, no or off", name, value)
}
