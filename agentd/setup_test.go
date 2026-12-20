package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestPairURLNeedsHTTPS(t *testing.T) {
	for _, u := range []string{"http://box:7787", "box.example.dev", "handy://pair"} {
		if checkPairURL(u) == nil {
			t.Errorf("%s: accepted", u)
		}
	}
	for _, u := range []string{"", "https://handy-box.example.dev"} {
		if err := checkPairURL(u); err != nil {
			t.Errorf("%s: %v", u, err)
		}
	}
}

func TestPosixShell(t *testing.T) {
	for in, want := range map[string]string{"/bin/zsh": "/bin/zsh", "/usr/bin/bash": "/usr/bin/bash", "/bin/sh": "/bin/sh",
		"/usr/bin/fish": "bash", "/usr/bin/nu": "bash", "": "bash"} {
		if got := posixShell(in); got != want {
			t.Errorf("%q: %q, want %q", in, got, want)
		}
	}
}

func TestUnitExec(t *testing.T) {
	if got := unitExec("[Service]\nExecStart=%h/.local/bin/agentd -addr x\n"); got != home+"/.local/bin/agentd" {
		t.Fatalf("got %q", got)
	}
}

// Uninstalling takes out agentd's hooks only: other hooks and settings stay.
func TestUninstallHooks(t *testing.T) {
	old := home
	home = t.TempDir()
	defer func() { home = old }()
	os.MkdirAll(filepath.Join(home, ".claude"), 0o700)
	path := filepath.Join(home, ".claude/settings.json")
	os.WriteFile(path, []byte(`{"model":"opus","hooks":{"Stop":[{"hooks":[{"type":"command","command":"notify-send done"}]}]}}`), 0o644)
	if err := installHooks("/bin/agentd"); err != nil {
		t.Fatal(err)
	}
	removed, err := uninstallHooks("/bin/agentd")
	if err != nil || !removed {
		t.Fatalf("removed %v, %v", removed, err)
	}
	b, _ := os.ReadFile(path)
	if strings.Contains(string(b), "agentd hook") {
		t.Fatalf("hook left: %s", b)
	}
	var s struct {
		Model string
		Hooks map[string][]any
	}
	json.Unmarshal(b, &s)
	if s.Model != "opus" || len(s.Hooks) != 1 || len(s.Hooks["Stop"]) != 1 {
		t.Fatalf("lost other settings: %s", b)
	}
	if removed, _ := uninstallHooks("/bin/agentd"); removed {
		t.Fatal("removed twice")
	}
}

// A finished op over a week old is deleted as ops are listed; a recent one stays.
func TestListOpsPrunes(t *testing.T) {
	old := opsDir
	opsDir = t.TempDir()
	defer func() { opsDir = old; opsCache.expire() }()
	week := time.Now().Add(-8 * 24 * time.Hour).Unix()
	for _, op := range []*Op{{ID: "old", Status: "done", Started: week, Ended: week}, {ID: "new", Status: "failed", Started: 1, Ended: time.Now().Unix()}} {
		op.save()
		os.WriteFile(filepath.Join(opsDir, op.ID+".log"), nil, 0o600)
	}
	ops := listOps()
	if len(ops) != 1 || ops[0].ID != "new" {
		t.Fatalf("ops: %+v", ops)
	}
	if _, err := os.Stat(filepath.Join(opsDir, "old.log")); err == nil {
		t.Fatal("old log kept")
	}
}
