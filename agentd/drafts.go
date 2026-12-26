package main

import (
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"sync"
	"time"
)

// What's typed and not yet sent, so it can be continued on another device: a session's reply,
// a new chat's first message, answers to Claude's questions. The clients name them; the newest
// edit wins, and a cleared one is kept (empty) so the clear reaches the other devices too.

type Draft struct {
	Text string `json:"text"`
	At   int64  `json:"at"` // when it was typed, unix ms
}

var drafts = struct {
	sync.Mutex
	m       map[string]Draft
	version int
	file    string
}{file: filepath.Join(home, ".local/state/agentd/drafts.json")}

// loadDrafts reads the file once; drafts is held.
func loadDrafts() {
	if drafts.m == nil {
		drafts.m = map[string]Draft{}
		if b, err := os.ReadFile(drafts.file); err == nil {
			json.Unmarshal(b, &drafts.m)
		}
	}
}

// saveDraft keeps d unless a newer edit of key is already there.
func saveDraft(key string, d Draft) error {
	drafts.Lock()
	defer drafts.Unlock()
	loadDrafts()
	// A clock ahead of ours mustn't beat every later edit
	d.At = min(d.At, time.Now().UnixMilli())
	if old, ok := drafts.m[key]; ok && old.At >= d.At {
		return nil
	}
	drafts.m[key] = d
	stale := time.Now().AddDate(0, -3, 0).UnixMilli()
	for k, old := range drafts.m {
		if old.At < stale {
			delete(drafts.m, k)
		}
	}
	drafts.version++
	b, err := json.Marshal(drafts.m)
	if err != nil {
		return err
	}
	os.MkdirAll(filepath.Dir(drafts.file), 0o755)
	return os.WriteFile(drafts.file, b, 0o600)
}

// draftsSince is every draft, as the event streams send them, if they changed after version.
func draftsSince(version int) ([]byte, int) {
	drafts.Lock()
	defer drafts.Unlock()
	if drafts.version == version {
		return nil, version
	}
	loadDrafts()
	b, _ := json.Marshal(drafts.m)
	return b, drafts.version
}

// handleDraft saves {"Key", "Text", "At"}; an empty Text clears it.
func (d *daemon) handleDraft(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Key, Text string
		At        int64 `json:",string"`
	}
	if json.NewDecoder(r.Body).Decode(&body) != nil || body.Key == "" || body.At <= 0 {
		http.Error(w, "need Key and At", http.StatusBadRequest)
		return
	}
	if err := saveDraft(body.Key, Draft{body.Text, body.At}); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	writeJSON(w, struct{}{})
}
