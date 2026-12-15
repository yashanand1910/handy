package main

import (
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

// Blocked sessions: a turn that ended because a plan refused it (Claude's 5-hour or weekly
// limit, ChatGPT's limit, OpenRouter's credit). The session waits, locked, until the limit
// resets, then continues by itself (auto-resume, on by default); or you switch it to a model
// another plan pays for, which clears the block at once.

// Blocked is what the app shows for a blocked session (Agent.Blocked).
type Blocked struct {
	Kind    string `json:"kind"`             // limit | credit
	Plan    string `json:"plan"`             // claude | chatgpt | openrouter: whose limit
	Window  string `json:"window,omitempty"` // Claude's limit that's used up: "5-hour", "Week", "Week · Fable"
	Message string `json:"message"`          // in a few words: "Claude's 5-hour limit"
	Model   string `json:"model,omitempty"`  // the model that was refused
	At      int64  `json:"at"`               // when, unix seconds
	// ResetsAt: when it can go on, unix seconds; 0 when nobody says (ChatGPT, OpenRouter's
	// credit): then only Retry or another model gets it going
	ResetsAt   int64 `json:"resetsAt,omitempty"`
	AutoResume bool  `json:"autoResume"` // it continues by itself at ResetsAt
}

// transientWait is how long a rate limit with no known reset (not a plan's limit: the
// provider limiting requests for a while) holds the session.
const transientWait = 5 * time.Minute

// blockedFor says whether a session is blocked, and how. Only while it's idle, and only while
// it's still on the plan that refused it: switching to another plan's model clears it.
func blockedFor(id, current string, t transcript, now time.Time) *Blocked {
	e := t.apiErr
	if e == nil || e.kind == "" {
		return nil
	}
	plan := planOf(e.model)
	if current != "" && planOf(current) != plan {
		return nil
	}
	b := &Blocked{Kind: e.kind, Plan: plan, Model: e.model, At: e.at.Unix()}
	switch {
	case e.kind == "credit":
		b.Message = "OpenRouter credit ran out"
	case plan == "chatgpt":
		b.Message = "ChatGPT usage limit"
	case plan == "claude":
		if l, ok := fullLimit(e.model, e.at, now); ok {
			b.Window, b.ResetsAt = l.Label, l.ResetsAt.Unix()
			b.Message = map[string]string{"5-hour": "Claude's 5-hour limit", "Week": "Claude's weekly limit"}[l.Label]
			if b.Message == "" {
				_, only, _ := strings.Cut(l.Label, " · ")
				b.Message = "Claude's weekly " + only + " limit"
			}
		} else {
			b.Message, b.ResetsAt = "Claude is limiting requests", e.at.Add(transientWait).Unix()
		}
	default:
		b.Message, b.ResetsAt = "OpenRouter is limiting requests", e.at.Add(transientWait).Unix()
	}
	b.AutoResume = b.ResetsAt > 0 && !resumes.off(id)
	return b
}

// locked: nothing can get through yet (the app locks the reply box; agentd holds replies).
func (b *Blocked) locked(now time.Time) bool {
	return b != nil && b.ResetsAt > now.Unix()
}

// until says when it can go on, for a notification: "in 4h 52m", or how to get it going.
func (b *Blocked) until(now time.Time) string {
	if b.ResetsAt == 0 {
		return "switch model or retry"
	}
	d := time.Unix(b.ResetsAt, 0).Sub(now).Round(time.Minute)
	left := fmt.Sprintf("%dm", int(d.Minutes()))
	if d >= time.Hour {
		left = fmt.Sprintf("%dh %dm", int(d.Hours()), int(d.Minutes())%60)
	}
	if b.AutoResume {
		return "continues in " + left
	}
	return "resets in " + left
}

// --- auto-resume ---

// resumes is what auto-resume knows, kept across restarts (an update restarts agentd, and
// a 5-hour wait outlasts that):
//   - off: sessions you turned it off for
//   - armed: blocks seen while their reset was still ahead (error message id -> session). Only
//     those continue by themselves; one found long after its reset (an old session, a restart
//     much later) waits for you.
//   - done: blocks already continued, until the reply lands
var resumes = &resumeState{Off: map[string]bool{}, Armed: map[string]string{}, Done: map[string]bool{}}

type resumeState struct {
	mu     sync.Mutex
	loaded bool
	Off    map[string]bool   `json:"off"`
	Armed  map[string]string `json:"armed"`
	Done   map[string]bool   `json:"done"`
}

var resumeFile = filepath.Join(home, ".local/state/agentd/resume.json")

func (r *resumeState) load() {
	if !r.loaded {
		json.Unmarshal([]byte(readFile(resumeFile)), r)
		for _, m := range []*map[string]bool{&r.Off, &r.Done} {
			if *m == nil {
				*m = map[string]bool{}
			}
		}
		if r.Armed == nil {
			r.Armed = map[string]string{}
		}
		r.loaded = true
	}
}

func (r *resumeState) save() {
	b, _ := json.Marshal(r)
	os.WriteFile(resumeFile, b, 0o600)
}

func (r *resumeState) off(id string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.load()
	return r.Off[id]
}

// handleAutoResume turns a session's auto-resume on or off {"ID", "On": "true"|"false"}.
func (d *daemon) handleAutoResume(w http.ResponseWriter, r *http.Request) {
	body, ok := decode(r)
	if !ok || body["ID"] == "" {
		http.Error(w, "need ID and On", http.StatusBadRequest)
		return
	}
	resumes.mu.Lock()
	resumes.load()
	if body["On"] == "true" {
		delete(resumes.Off, body["ID"])
	} else {
		resumes.Off[body["ID"]] = true
	}
	resumes.save()
	resumes.mu.Unlock()
	scanCache.expire()
	log.Printf("auto-resume %s: %s", short(body["ID"]), body["On"])
	writeJSON(w, map[string]bool{"ok": true})
}

// autoResume continues blocked sessions whose limit has reset: replies you queued meanwhile
// go out (pump), or, with none, "Continue." Run from the queue's loop.
func (d *daemon) autoResume() {
	now := time.Now()
	agents := d.sessions()
	resumes.mu.Lock()
	resumes.load()
	changed := false
	blocks := map[string]bool{}
	var due []Agent
	for _, a := range agents {
		b := a.Blocked
		if b == nil || a.blockedID == "" || b.ResetsAt == 0 {
			continue
		}
		blocks[a.blockedID] = true
		if resumes.Done[a.blockedID] {
			continue
		}
		reset := time.Unix(b.ResetsAt, 0)
		if _, armed := resumes.Armed[a.blockedID]; !armed {
			if now.After(reset.Add(2 * time.Minute)) {
				continue // found after the fact: yours to continue
			}
			resumes.Armed[a.blockedID], changed = a.ID, true
		}
		// A little past the reset: the window has rolled over everywhere by then
		if b.AutoResume && now.After(reset.Add(15*time.Second)) {
			d.mu.Lock()
			queued := len(d.queue[a.ID]) > 0
			ready := queued || d.setQueue(a.ID, []*reply{{Text: "Continue."}})
			d.mu.Unlock()
			if !ready {
				continue // stay armed until the queue can be saved
			}
			log.Printf("auto-resume %s: %s reset, continuing (%v queued)", short(a.ID), b.Message, queued)
			resumes.Done[a.blockedID], changed = true, true
			delete(resumes.Armed, a.blockedID)
			due = append(due, a)
		}
	}
	// Blocks that are over (a reply, a message from you, a closed session) are forgotten
	for id := range resumes.Done {
		if !blocks[id] {
			delete(resumes.Done, id)
			changed = true
		}
	}
	for id := range resumes.Armed {
		if !blocks[id] {
			delete(resumes.Armed, id)
			changed = true
		}
	}
	if changed {
		resumes.save()
	}
	resumes.mu.Unlock()

	for _, a := range due {
		d.pump(a.ID)
	}
}

// --- agentd's own small asks (titles, tap-to-answer choices) ---

// quickFallback answers agentd's own small asks when Haiku can't (Claude's limit is used up,
// say): fast, a fraction of a cent, through the model gateway on OpenRouter's credit.
const quickFallback = "openrouter/google/gemini-3.8-flash"

// quickModels: Haiku on your Claude plan, then the fallback, if the gateway can run it.
// Haiku is skipped while Claude's limit is known to be used up.
func quickModels() []string {
	var models []string
	if _, full := fullLimit("haiku", time.Time{}, time.Now()); !full {
		models = append(models, "haiku")
	}
	catalog.Lock()
	for _, m := range catalog.c.Models {
		if m.ID == quickFallback && len(gatewayEnv()) > 0 {
			models = append(models, quickFallback)
		}
	}
	catalog.Unlock()
	if len(models) == 0 {
		models = []string{"haiku"} // nothing else: try it anyway
	}
	return models
}

// gatewayEnv is Claude Code's own settings env (ANTHROPIC_BASE_URL and its header for the
// model gateway), for a claude run without settings that needs another lab's model.
func gatewayEnv() []string {
	var s struct {
		Env map[string]string `json:"env"`
	}
	json.Unmarshal([]byte(readFile(filepath.Join(home, ".claude/settings.json"))), &s)
	if s.Env["ANTHROPIC_BASE_URL"] == "" {
		return nil
	}
	var env []string
	for k, v := range s.Env {
		if strings.HasPrefix(k, "ANTHROPIC_") {
			env = append(env, k+"="+v)
		}
	}
	return env
}
