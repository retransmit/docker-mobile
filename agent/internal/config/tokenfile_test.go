package config

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// tokenFile writes content to a file of its own and returns the path.
func tokenFile(t *testing.T, content string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "shared")
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestTheSharedTokenCanComeFromAFile(t *testing.T) {
	const token = "sEcReT-0123456789abcdef"
	for name, content := range map[string]string{
		"the token alone":                     token,
		"a line feed after it":                token + "\n",
		"a Windows line ending after it":      token + "\r\n",
		"blank lines after it":                token + "\n\n\n",
		"a byte order mark in front":          "\xEF\xBB\xBF" + token + "\r\n",
		"spaces inside are the user's affair": "correct horse battery staple\n",
	} {
		cfg, err := Load(env("AGENT_TOKEN_FILE", tokenFile(t, content)), false)
		if err != nil {
			t.Errorf("%s: %v", name, err)
			continue
		}
		want := token
		if strings.HasPrefix(content, "correct") {
			want = "correct horse battery staple"
		}
		if cfg.LegacyToken != want {
			t.Errorf("%s: the token read has %d bytes, want the %d of the token", name, len(cfg.LegacyToken), len(want))
		}
		if cfg.LegacyTokenFrom != "the token in AGENT_TOKEN_FILE" {
			t.Errorf("%s: LegacyTokenFrom = %q", name, cfg.LegacyTokenFrom)
		}
	}
}

func TestWithoutASharedTokenNothingNamesOne(t *testing.T) {
	cfg, err := Load(env(), false)
	if err != nil {
		t.Fatal(err)
	}
	if cfg.LegacyToken != "" || cfg.LegacyTokenFrom != "" {
		t.Fatalf("token %q from %q, want neither", cfg.LegacyToken, cfg.LegacyTokenFrom)
	}
}

func TestBothTokenSettingsTogetherStopTheAgent(t *testing.T) {
	const token = "sEcReT-0123456789abcdef"
	_, err := Load(env("AGENT_TOKEN", token, "AGENT_TOKEN_FILE", tokenFile(t, token)), false)
	if err == nil || !strings.Contains(err.Error(), "AGENT_TOKEN and AGENT_TOKEN_FILE are both set") {
		t.Fatalf("err = %v", err)
	}
	if strings.Contains(err.Error(), "sEcReT") {
		t.Fatalf("the error prints the token: %v", err)
	}
}

func TestATokenFileThatCannotBeUsedStopsTheAgent(t *testing.T) {
	const token = "sEcReT-0123456789abcdef"
	missing := filepath.Join(t.TempDir(), "not-there")
	folder := t.TempDir()
	utf16 := "\xFF\xFE" + strings.Join(strings.Split(token, ""), "\x00") + "\x00\r\x00\n\x00"
	for name, c := range map[string]struct{ path, want string }{
		"a file that is not there":        {missing, "names a file that cannot be used"},
		"a folder":                        {folder, "is not a file"},
		"the token itself in the setting": {token, "must be the full path"},
		"a path that is not a full one":   {"sEcReT/shared", "must be the full path"},
		// A token can begin with a slash, and then passes for a full path
		// where a slash begins one. Whichever error it gets, it is not in it.
		"a token that begins with a slash": {"/" + token, ""},
		"one with more slashes in it":      {"/sEcReT/0123456789/abcdef", ""},
		"a carriage return after the path": {tokenFile(t, token) + "\r", "carriage return"},
		"a space after the path":           {tokenFile(t, token) + " ", "white space"},
		"an empty file":                    {tokenFile(t, ""), "is empty"},
		"a file with a line ending only":   {tokenFile(t, "\r\n"), "is empty"},
		"a file far too large for a token": {tokenFile(t, strings.Repeat("sEcReT", 1000)), "larger than 4096 bytes"},
		"what PowerShell 5 writes with >":  {tokenFile(t, utf16), "UTF-16"},
		"a short token":                    {tokenFile(t, "sEcReT-01234567\n"), "the token in AGENT_TOKEN_FILE is too short"},
		"a space after the token":          {tokenFile(t, token+" \n"), "the token in AGENT_TOKEN_FILE ends with white space"},
		"a space before the token":         {tokenFile(t, " "+token+"\n"), "the token in AGENT_TOKEN_FILE starts with white space"},
		"two lines":                        {tokenFile(t, token+"\n"+token+"\n"), "the token in AGENT_TOKEN_FILE contains a control character"},
		"a token shaped like a device's":   {tokenFile(t, "dm1.abcd1234.sEcReT-would-never-match\n"), `must not start with "dm1."`},
	} {
		_, err := Load(env("AGENT_TOKEN_FILE", c.path), false)
		if err == nil {
			t.Errorf("%s: accepted", name)
			continue
		}
		if !strings.Contains(err.Error(), "AGENT_TOKEN_FILE") || !strings.Contains(err.Error(), c.want) {
			t.Errorf("%s: err = %v, want one that names AGENT_TOKEN_FILE and says %q", name, err, c.want)
		}
		if strings.Contains(err.Error(), "sEcReT") {
			t.Errorf("%s: the error prints the token: %v", name, err)
		}
		if strings.Contains(err.Error(), "\n") {
			t.Errorf("%s: the error is more than one line: %q", name, err)
		}
	}
	// The path of a file that is not there is not repeated either: nothing
	// tells it from a token.
	if _, err := Load(env("AGENT_TOKEN_FILE", missing), false); err == nil || strings.Contains(err.Error(), "not-there") {
		t.Errorf("a file that is not there: err = %v, want one without the value of the setting", err)
	}
}

func TestATokenFileTheAgentMayNotReadSaysWhatHelps(t *testing.T) {
	path := tokenFile(t, "sEcReT-0123456789abcdef\n")
	if err := os.Chmod(path, 0); err != nil {
		t.Fatal(err)
	}
	_, err := Load(env("AGENT_TOKEN_FILE", path), false)
	if err == nil {
		// Root reads a file whatever its mode says, and so does every user
		// on Windows.
		t.Skip("this user reads the file although it is closed to everyone")
	}
	for _, want := range []string{"AGENT_TOKEN_FILE", path, "the permissions of the file and of the folders it lies in", "chown"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("the error does not say %q: %v", want, err)
		}
	}
	if strings.Contains(err.Error(), "sEcReT") || strings.Contains(err.Error(), "\n") {
		t.Errorf("the error prints the token or is more than one line: %q", err)
	}
}

func TestListenReadsNothingButWhereTheAgentListens(t *testing.T) {
	for name, c := range map[string]struct {
		env      []string
		flag     bool
		addr     string
		insecure bool
	}{
		"nothing set":            {nil, false, ":8443", false},
		"the flag":               {nil, true, ":8080", true},
		"the switch":             {[]string{"AGENT_INSECURE_HTTP", "1"}, false, ":8080", true},
		"an address":             {[]string{"AGENT_LISTEN", "127.0.0.1:9000"}, false, "127.0.0.1:9000", false},
		"an address, plain HTTP": {[]string{"AGENT_LISTEN", "127.0.0.1:9000", "AGENT_INSECURE_HTTP", "on"}, false, "127.0.0.1:9000", true},
		// What Load would refuse is none of its business.
		"a token file that is not there":        {[]string{"AGENT_TOKEN_FILE", filepath.Join(t.TempDir(), "not-there")}, false, ":8443", false},
		"a shared token that is too short":      {[]string{"AGENT_TOKEN", "short"}, false, ":8443", false},
		"an address to advertise that is wrong": {[]string{"AGENT_ADVERTISE", "http://x"}, false, ":8443", false},
	} {
		addr, insecure, err := Listen(env(c.env...), c.flag)
		if err != nil || addr != c.addr || insecure != c.insecure {
			t.Errorf("%s: Listen = %q, %v, %v; want %q, %v", name, addr, insecure, err, c.addr, c.insecure)
		}
	}
	if _, _, err := Listen(env("AGENT_LISTEN", "8443"), false); err == nil || !strings.Contains(err.Error(), "AGENT_LISTEN") {
		t.Errorf("an address without a port: err = %v, want one that names AGENT_LISTEN", err)
	}
	if _, _, err := Listen(env("AGENT_INSECURE_HTTP", "maybe"), false); err == nil || !strings.Contains(err.Error(), "AGENT_INSECURE_HTTP") {
		t.Errorf("a switch that is neither on nor off: err = %v, want one that names AGENT_INSECURE_HTTP", err)
	}
}

func TestTheErrorsOfATokenFromTheEnvironmentStillNameIt(t *testing.T) {
	_, err := Load(env("AGENT_TOKEN", "fifteen-chars-x"), false)
	if err == nil || !strings.HasPrefix(err.Error(), "AGENT_TOKEN is too short") {
		t.Fatalf("err = %v", err)
	}
	if strings.Contains(err.Error(), "FILE") {
		t.Fatalf("the error speaks of a file: %v", err)
	}
}
