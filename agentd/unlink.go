package main

import (
	"encoding/json"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
)

// Links you removed from a session: they're no longer tracked there, however often they're
// mentioned again.

var unlinked = struct {
	sync.Mutex
	m    map[string][]string // session id: the links removed
	file string
}{file: filepath.Join(home, ".local/state/agentd/unlinked.json")}

// linkKey is the thing a link is about, as the app keys it (LinkCache.item): two links to one
// PR (its page, its files) are one.
func linkKey(link string) string {
	u, err := url.Parse(link)
	if err != nil {
		return link
	}
	p := strings.Split(strings.Trim(u.Path, "/"), "/")
	switch strings.TrimPrefix(u.Hostname(), "www.") {
	case "github.com":
		if len(p) >= 4 && (p[2] == "pull" || p[2] == "issues") {
			return "github/" + strings.Join(p[:4], "/")
		}
		if len(p) >= 5 && p[2] == "actions" && p[3] == "runs" {
			return "github/" + strings.Join(p[:5], "/")
		}
	case "linear.app":
		if len(p) >= 3 && p[1] == "issue" {
			return "linear/" + strings.ToUpper(p[2])
		}
	case "marshal.cedana.ai":
		if len(p) >= 2 && p[0] == "integrations" {
			return "marshal/" + strings.ToUpper(p[1])
		}
	}
	return link
}

// removedLinks is what you removed from a session.
func removedLinks(id string) []string {
	unlinked.Lock()
	defer unlinked.Unlock()
	loadUnlinked()
	return unlinked.m[id]
}

// loadUnlinked reads the file once; unlinked is held.
func loadUnlinked() {
	if unlinked.m == nil {
		unlinked.m = map[string][]string{}
		if b, err := os.ReadFile(unlinked.file); err == nil {
			json.Unmarshal(b, &unlinked.m)
		}
	}
}

func unlink(id, link string) error {
	unlinked.Lock()
	defer unlinked.Unlock()
	loadUnlinked()
	if slices.Contains(unlinked.m[id], link) {
		return nil
	}
	unlinked.m[id] = append(unlinked.m[id], link)
	b, err := json.Marshal(unlinked.m)
	if err != nil {
		return err
	}
	os.MkdirAll(filepath.Dir(unlinked.file), 0o755)
	return os.WriteFile(unlinked.file, b, 0o644)
}

// without drops the removed links from links.
func without(links, removed []string) []string {
	if len(removed) == 0 {
		return links
	}
	gone := map[string]bool{}
	for _, l := range removed {
		gone[linkKey(l)] = true
	}
	var out []string
	for _, l := range links {
		if !gone[linkKey(l)] {
			out = append(out, l)
		}
	}
	return out
}

// handleUnlink removes a link from a session {"ID", "URL"}.
func (d *daemon) handleUnlink(w http.ResponseWriter, r *http.Request) {
	body, ok := decode(r)
	if !ok || body["ID"] == "" || body["URL"] == "" {
		http.Error(w, "need ID and URL", http.StatusBadRequest)
		return
	}
	if err := unlink(body["ID"], body["URL"]); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	writeJSON(w, struct{}{})
}
