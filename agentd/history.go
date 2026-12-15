package main

import (
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
)

// Past is a session from the transcripts, running or not, for picking one to continue.
type Past struct {
	ID       string `json:"id"`
	Cwd      string `json:"cwd"`
	Title    string `json:"title"`
	Updated  int64  `json:"updated"`
	Messages int    `json:"messages"`
	Running  bool   `json:"running"`
}

// Claude Code keeps a project's transcripts in ~/.claude/projects/<cwd, non-alphanumerics as ->.
var projectDirName = regexp.MustCompile(`[^A-Za-z0-9]`)

// othersSessions are the sessions another machine ran last, by id: scripts/claude-history
// syncs every machine's transcripts to every machine and lists those after each sync. Only
// the machine that ran a session shows it, and counts its tokens.
func othersSessions() map[string]bool {
	out := map[string]bool{}
	for _, id := range strings.Fields(readFile(filepath.Join(home, ".local/state/claude-history/others"))) {
		out[id] = true
	}
	return out
}

// handleHistory lists recent sessions, newest first: in one project (?cwd=), or everywhere.
func (d *daemon) handleHistory(w http.ResponseWriter, r *http.Request) {
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	if limit <= 0 || limit > 100 {
		limit = 30
	}
	dirs := filepath.Join(home, ".claude/projects", "*")
	if cwd := r.URL.Query().Get("cwd"); cwd != "" {
		dirs = filepath.Join(home, ".claude/projects", projectDirName.ReplaceAllString(cwd, "-"))
	}
	files := transcriptFiles(filepath.Join(dirs, "*.jsonl"))
	type file struct {
		id  string
		mod time.Time
	}
	var list []file
	others := othersSessions()
	for _, f := range files {
		if others[strings.TrimSuffix(filepath.Base(f), ".jsonl")] {
			continue
		}
		if st, err := os.Stat(f); err == nil && st.Size() > 0 {
			list = append(list, file{strings.TrimSuffix(filepath.Base(f), ".jsonl"), st.ModTime()})
		}
	}
	sort.Slice(list, func(i, j int) bool { return list[i].mod.After(list[j].mod) })

	running := map[string]bool{}
	for _, a := range d.sessions() {
		running[a.ID] = true
	}
	out := []Past{}
	for _, f := range list {
		if len(out) == limit {
			break
		}
		t := readTranscript(f.id)
		if len(t.messages) == 0 {
			continue // e.g. a session that never got a prompt
		}
		title := t.title
		if title == "" {
			title = firstLine(t.prompt)
		}
		out = append(out, Past{f.id, t.cwd, title, f.mod.Unix(), len(t.messages), running[f.id]})
	}
	writeJSON(w, out)
}
