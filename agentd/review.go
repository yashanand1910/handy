package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"strings"
)

// Reviewing what a session changed (GET /sessions/{id}/edits?scope=turn|session): every
// file its Edit and Write tools touched, as it was before and as it is now. The transcript
// keeps each edit's patch, so "before" is the file now with those patches undone, newest
// first. That works for any path (a worktree elsewhere too), and ignores what other sessions
// changed in the same repo. A file changed since in a way the patches don't explain can't be
// undone exactly: it comes without "before", with why.

type EditedFile struct {
	Path    string  `json:"path"`
	Before  *string `json:"before"`            // null: the session created it
	Now     *string `json:"now"`               // null: it's gone now
	Problem string  `json:"problem,omitempty"` // why before is missing
}

type Edits struct {
	Prompt string       `json:"prompt"` // what you asked in the turn ("" for the whole session)
	At     int64        `json:"at"`
	Files  []EditedFile `json:"files"`
}

// fileEdit is one Edit or Write, as the transcript keeps its result.
type fileEdit struct {
	FilePath        string  `json:"filePath"`
	Type            string  `json:"type"` // create | update (Write); "" for Edit
	OriginalFile    *string `json:"originalFile"`
	StructuredPatch []hunk  `json:"structuredPatch"`
}

type hunk struct {
	OldStart int      `json:"oldStart"`
	NewStart int      `json:"newStart"`
	Lines    []string `json:"lines"`
}

type turnEdits struct {
	prompt string
	at     int64
	edits  []fileEdit
}

// sessionTurns reads a transcript's turns (from each message of yours) and their edits.
func sessionTurns(id string) ([]turnEdits, error) {
	path := transcriptPath(id)
	if path == "" {
		return nil, errors.New("no such session on this machine")
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	var turns []turnEdits
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 1<<20), 256<<20)
	for sc.Scan() {
		var e struct {
			entry
			Result json.RawMessage `json:"toolUseResult"`
		}
		if json.Unmarshal(sc.Bytes(), &e) != nil || e.Type != "user" || e.IsSidechain || e.IsCompact {
			continue
		}
		for _, b := range blocks(e.Message.Content) {
			if b.Type == "text" && !e.IsMeta && !strings.HasPrefix(strings.TrimSpace(b.Text), "<") &&
				!strings.HasPrefix(b.Text, "[Request interrupted") {
				turns = append(turns, turnEdits{prompt: b.Text, at: e.Timestamp.Unix()})
			}
		}
		var fe fileEdit
		if len(e.Result) > 0 && e.Result[0] == '{' && json.Unmarshal(e.Result, &fe) == nil && fe.FilePath != "" &&
			(fe.StructuredPatch != nil || fe.Type == "create" || fe.OriginalFile != nil) {
			if len(turns) == 0 {
				turns = append(turns, turnEdits{})
			}
			turns[len(turns)-1].edits = append(turns[len(turns)-1].edits, fe)
		}
	}
	return turns, sc.Err()
}

// review works out each file's before and now from a run of edits, oldest first.
func review(edits []fileEdit) []EditedFile {
	var order []string
	byPath := map[string][]fileEdit{}
	for _, e := range edits {
		if _, ok := byPath[e.FilePath]; !ok {
			order = append(order, e.FilePath)
		}
		byPath[e.FilePath] = append(byPath[e.FilePath], e)
	}
	files := []EditedFile{}
	for _, p := range order {
		f := EditedFile{Path: p}
		var state *string
		if b, err := os.ReadFile(p); err == nil {
			s := string(b)
			state = &s
			f.Now = &s
		}
		es := byPath[p]
		for i := len(es) - 1; i >= 0 && f.Problem == ""; i-- {
			e := es[i]
			switch {
			case e.OriginalFile != nil: // the whole file as it was, when the transcript kept it
				s := *e.OriginalFile
				state = &s
			case e.Type == "create":
				state = nil
			case state == nil:
				f.Problem = "it's gone, so its edits can't be undone"
			default:
				s, err := unpatch(*state, e.StructuredPatch)
				if err != nil {
					f.Problem = err.Error()
				}
				state = &s
			}
		}
		if f.Problem == "" {
			f.Before = state
			if (state == nil && f.Now == nil) || (state != nil && f.Now != nil && *state == *f.Now) {
				continue // back as it was: nothing to review
			}
		}
		files = append(files, f)
	}
	return files
}

// unpatch undoes one edit's hunks (bottom first, so the line numbers above stay right).
// Each hunk's new lines are looked for where the patch put them, else nearby (lines above
// may have moved since).
func unpatch(text string, hunks []hunk) (string, error) {
	lines := strings.Split(text, "\n")
	for i := len(hunks) - 1; i >= 0; i-- {
		h := hunks[i]
		var old, cur []string
		for _, l := range h.Lines {
			if l == "" || l[0] == '\\' {
				continue
			}
			switch l[0] {
			case ' ':
				old, cur = append(old, l[1:]), append(cur, l[1:])
			case '-':
				old = append(old, l[1:])
			case '+':
				cur = append(cur, l[1:])
			}
		}
		at := findLines(lines, cur, h.NewStart-1)
		if at < 0 {
			return text, errors.New("it changed since in ways its edits don't explain")
		}
		lines = append(lines[:at], append(append([]string{}, old...), lines[at+len(cur):]...)...)
	}
	return strings.Join(lines, "\n"), nil
}

// findLines is where want starts in lines: at hint, else the nearest match.
func findLines(lines, want []string, hint int) int {
	match := func(at int) bool {
		if at < 0 || at+len(want) > len(lines) {
			return false
		}
		for i, w := range want {
			if lines[at+i] != w {
				return false
			}
		}
		return true
	}
	if len(want) == 0 {
		return max(0, min(hint, len(lines)))
	}
	for d := 0; d <= len(lines); d++ {
		if match(hint - d) {
			return hint - d
		}
		if match(hint + d) {
			return hint + d
		}
	}
	return -1
}

func (d *daemon) handleEdits(w http.ResponseWriter, r *http.Request) {
	turns, err := sessionTurns(r.PathValue("id"))
	if err != nil {
		http.Error(w, err.Error(), http.StatusNotFound)
		return
	}
	var out Edits
	if r.URL.Query().Get("scope") == "session" {
		var all []fileEdit
		for _, t := range turns {
			all = append(all, t.edits...)
		}
		if len(turns) > 0 {
			out.At = turns[0].at
		}
		out.Files = review(all)
	} else { // the latest turn that changed files
		out.Files = []EditedFile{}
		for i := len(turns) - 1; i >= 0; i-- {
			if len(turns[i].edits) > 0 {
				out = Edits{Prompt: turns[i].prompt, At: turns[i].at, Files: review(turns[i].edits)}
				break
			}
		}
	}
	writeJSON(w, out)
}
