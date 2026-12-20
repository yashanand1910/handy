package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Claude Code runs `agentd hook` on session and turn events (installed in
// ~/.claude/settings.json by install.sh). That's how agentd sees every session, whatever
// started it (a host, a terminal), and knows its status without asking
// the front end.

// hookEvent is the JSON Claude Code passes a hook on stdin, plus the claude process's pid.
type hookEvent struct {
	Session   string          `json:"session_id"`
	Cwd       string          `json:"cwd"`
	Event     string          `json:"hook_event_name"`
	Tool      string          `json:"tool_name"`
	ToolInput json.RawMessage `json:"tool_input"`
	Message   string          `json:"message"`
	Kind      string          `json:"notification_type"`
	Pid       int             `json:"pid"`
}

// hookState is what the hooks say about one session.
type hookState struct {
	pid      int
	cwd      string
	status   string // working | waiting | idle
	activity string
	at       time.Time
}

// runHook is `agentd hook`: forward stdin to the local agentd and never fail or block
// Claude, whatever happens.
func runHook() {
	in, _ := io.ReadAll(io.LimitReader(os.Stdin, 1<<20))
	var m map[string]any
	if json.Unmarshal(in, &m) != nil {
		return
	}
	m["pid"] = claudePid()
	body, _ := json.Marshal(m)
	req, _ := http.NewRequest("POST", "http://127.0.0.1:7787/hook", bytes.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(readFile(filepath.Join(confDir, "token"))))
	c := http.Client{Timeout: time.Second}
	if resp, err := c.Do(req); err == nil {
		resp.Body.Close()
	}
}

// claudePid walks up from the hook to the claude process that ran it (there may be a shell
// in between).
func claudePid() int {
	procs := readProcs()
	for pid, depth := os.Getppid(), 0; pid > 1 && depth < 8; pid, depth = procs[pid].ppid, depth+1 {
		p := procs[pid]
		if strings.Contains(p.comm, "claude") || (len(p.args) > 0 && strings.Contains(filepath.Base(p.args[0]), "claude")) {
			return pid
		}
	}
	return 0
}

func (d *daemon) handleHook(w http.ResponseWriter, r *http.Request) {
	var e hookEvent
	if json.NewDecoder(r.Body).Decode(&e) != nil || e.Session == "" {
		http.Error(w, "bad hook event", http.StatusBadRequest)
		return
	}
	defer scanCache.expire() // a hook means the status changed: show it at once
	d.mu.Lock()
	defer d.mu.Unlock()
	if e.Event == "SessionEnd" {
		delete(d.hooks, e.Session)
		return
	}
	h := d.hooks[e.Session]
	if h == nil {
		h = &hookState{status: "idle"}
		d.hooks[e.Session] = h
	}
	if e.Pid > 0 {
		h.pid = e.Pid
	}
	if e.Cwd != "" {
		h.cwd = e.Cwd
	}
	h.at = time.Now()
	switch e.Event {
	case "UserPromptSubmit":
		h.status, h.activity = "working", ""
	case "PreToolUse", "PostToolUse":
		h.status = "working"
		if e.Tool != "" {
			h.activity = toolSummary(block{Name: e.Tool, Input: e.ToolInput})
		}
	case "PermissionRequest":
		h.status = "waiting"
		h.activity = "Allow " + toolSummary(block{Name: e.Tool, Input: e.ToolInput}) + "?"
	case "Notification":
		if e.Kind == "permission_prompt" || strings.Contains(strings.ToLower(e.Message), "permission") {
			h.status, h.activity = "waiting", e.Message
		}
	case "Stop":
		h.status, h.activity = "idle", ""
	}
}

// hookSessions returns the sessions hooks know about whose claude process is still alive.
func (d *daemon) hookSessions() map[string]hookState {
	d.mu.Lock()
	defer d.mu.Unlock()
	out := map[string]hookState{}
	for id, h := range d.hooks {
		if h.pid > 0 && !alive(h.pid) {
			delete(d.hooks, id)
			continue
		}
		out[id] = *h
	}
	return out
}

func alive(pid int) bool {
	_, err := os.Stat(fmt.Sprintf("/proc/%d", pid))
	return err == nil
}

// installHooks adds `agentd hook` to ~/.claude/settings.json for every event agentd uses,
// leaving other settings and hooks alone. Run by `agentd install-hooks` (install.sh).
func installHooks(bin string) error {
	path := filepath.Join(home, ".claude/settings.json")
	settings := map[string]any{}
	if b, err := os.ReadFile(path); err == nil {
		if err := json.Unmarshal(b, &settings); err != nil {
			return fmt.Errorf("%s isn't JSON: %w", path, err)
		}
	}
	hooks, _ := settings["hooks"].(map[string]any)
	if hooks == nil {
		hooks = map[string]any{}
	}
	cmd := bin + " hook"
	for _, ev := range []string{"SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest", "Notification", "Stop"} {
		groups, _ := hooks[ev].([]any)
		present := false
		for _, g := range groups {
			b, _ := json.Marshal(g)
			present = present || bytes.Contains(b, []byte(cmd))
		}
		if !present {
			groups = append(groups, map[string]any{
				"hooks": []any{map[string]any{"type": "command", "command": cmd, "timeout": 5}},
			})
		}
		hooks[ev] = groups
	}
	settings["hooks"] = hooks
	b, _ := json.MarshalIndent(settings, "", "  ")
	return os.WriteFile(path, append(b, '\n'), 0o644)
}

// uninstallHooks removes what installHooks added (the hooks that run `bin hook`), leaving
// other settings and hooks alone. It reports whether there was anything to remove.
func uninstallHooks(bin string) (bool, error) {
	path := filepath.Join(home, ".claude/settings.json")
	b, err := os.ReadFile(path)
	if err != nil {
		return false, nil
	}
	settings := map[string]any{}
	if err := json.Unmarshal(b, &settings); err != nil {
		return false, fmt.Errorf("%s isn't JSON: %w", path, err)
	}
	hooks, _ := settings["hooks"].(map[string]any)
	cmd, removed := bin+" hook", false
	for ev, v := range hooks {
		groups, _ := v.([]any)
		kept := []any{}
		for _, g := range groups {
			gm, _ := g.(map[string]any)
			inner, _ := gm["hooks"].([]any)
			if gm == nil || inner == nil {
				kept = append(kept, g)
				continue
			}
			left := []any{}
			for _, h := range inner {
				if hm, _ := h.(map[string]any); hm != nil && hm["command"] == cmd {
					removed = true
					continue
				}
				left = append(left, h)
			}
			if len(left) > 0 {
				gm["hooks"] = left
				kept = append(kept, gm)
			}
		}
		if len(kept) > 0 {
			hooks[ev] = kept
		} else {
			delete(hooks, ev)
		}
	}
	if !removed {
		return false, nil
	}
	if len(hooks) == 0 {
		delete(settings, "hooks")
	}
	out, _ := json.MarshalIndent(settings, "", "  ")
	return true, os.WriteFile(path, append(out, '\n'), 0o644)
}
