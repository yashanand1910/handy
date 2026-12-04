package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

type Message struct {
	ID   string `json:"id"`   // stable: the transcript line's uuid, plus the block's index
	Role string `json:"role"` // user | assistant | tool
	Text string `json:"text"`
}

// transcript is what agentd needs from ~/.claude/projects/<cwd>/<id>.jsonl.
type transcript struct {
	cwd, title, prompt, activity string
	model                        string // of the latest reply, e.g. "Fable 5.2"
	done, total                  int
	todos                        []Todo
	midTurn                      bool // the last assistant message didn't end the turn
	unanswered                   bool // your last message has no reply yet (nor was it interrupted)
	messages                     []Message
	mod                          time.Time
}

type entry struct {
	Type        string `json:"type"`
	UUID        string `json:"uuid"`
	IsMeta      bool   `json:"isMeta"`
	IsSidechain bool   `json:"isSidechain"`
	Cwd         string `json:"cwd"`
	AITitle     string `json:"aiTitle"`
	CustomTitle string `json:"customTitle"`
	LastPrompt  string `json:"lastPrompt"`
	Message     struct {
		Content    json.RawMessage `json:"content"`
		StopReason string          `json:"stop_reason"`
		Model      string          `json:"model"`
	} `json:"message"`
}

type block struct {
	Type  string          `json:"type"`
	Text  string          `json:"text"`
	Name  string          `json:"name"`
	Input json.RawMessage `json:"input"`
}

type task struct{ subject, active, status string }

// Todo is one item of the session's todo list, for the app's progress card.
type Todo struct {
	Text   string `json:"text"`   // the active form while in progress
	Status string `json:"status"` // pending | in_progress | completed
}

var (
	cacheMu sync.Mutex
	cache   = map[string]cached{}
)

type cached struct {
	used time.Time // last read, for eviction
	size int64
	mod  time.Time
	t    transcript
	p    *parser
}

// sessionIDs are Claude's UUIDs. Ids come from the app, and go into a file path.
var validID = regexp.MustCompile(`^[A-Za-z0-9-]{1,64}$`)

// transcriptFiles globs transcripts, each once by its real path: project dirs can be
// symlinks to others (e.g. after moving between machines with different home dirs).
func transcriptFiles(pattern string) []string {
	m, _ := filepath.Glob(pattern)
	var out []string
	seen := map[string]bool{}
	for _, p := range m {
		if r, err := filepath.EvalSymlinks(p); err == nil && !seen[r] {
			seen[r] = true
			out = append(out, r)
		}
	}
	return out
}

func transcriptPath(id string) string {
	if !validID.MatchString(id) {
		return ""
	}
	m, _ := filepath.Glob(filepath.Join(home, ".claude/projects/*", id+".jsonl"))
	if len(m) == 0 {
		return ""
	}
	return m[0]
}

// readTranscript parses a session's transcript. When the file has only grown since the last
// read, it parses just the new part.
func readTranscript(id string) transcript {
	path := transcriptPath(id)
	st, err := os.Stat(path)
	if path == "" || err != nil {
		return transcript{}
	}
	cacheMu.Lock()
	defer cacheMu.Unlock()
	c, ok := cache[path]
	if ok && c.size == st.Size() && c.mod.Equal(st.ModTime()) {
		c.used = time.Now()
		cache[path] = c
		return c.t
	}
	// A parsed transcript holds every message; keep only the ones in use (a history
	// listing reads dozens once)
	for p, old := range cache {
		if time.Since(old.used) > 30*time.Minute {
			delete(cache, p)
		}
	}
	if !ok || st.Size() < c.p.offset {
		c = cached{p: &parser{tasks: map[string]*task{}}}
	}
	f, err := os.Open(path)
	if err != nil {
		return transcript{}
	}
	defer f.Close()
	f.Seek(c.p.offset, io.SeekStart)
	c.p.feed(bufio.NewReaderSize(f, 1<<20))
	c.size, c.mod, c.used = st.Size(), st.ModTime(), time.Now()
	c.t = c.p.result()
	c.t.mod = st.ModTime()
	cache[path] = c
	return c.t
}

// parser reads a transcript a chunk at a time, so a session that's mid-turn costs only its
// new lines, not a re-read of the whole (often tens of MB) file.
type parser struct {
	t         transcript
	todos     []task           // TodoWrite replaces the whole list
	tasks     map[string]*task // TaskCreate/TaskUpdate edit it by id
	taskOrder []string
	lastTool  string
	offset    int64 // bytes consumed: complete lines only
}

func parseTranscript(r *bufio.Reader) transcript {
	p := &parser{tasks: map[string]*task{}}
	p.feed(r)
	return p.result()
}

// feed parses the complete lines in r. A trailing partial line (still being written) is left
// for the next feed.
func (p *parser) feed(r *bufio.Reader) {
	t, tasks := &p.t, p.tasks
	for {
		line, err := r.ReadBytes('\n')
		if err != nil && len(line) > 0 {
			var probe entry // a final line without its newline counts only if it's whole JSON
			if json.Unmarshal(line, &probe) != nil {
				break
			}
		}
		p.offset += int64(len(line))
		if len(line) > 0 {
			var e entry
			if json.Unmarshal(line, &e) == nil {
				switch e.Type {
				case "ai-title":
					if t.title == "" || e.AITitle != "" {
						t.title = e.AITitle
					}
				case "custom-title":
					t.title = e.CustomTitle
				case "last-prompt":
					t.prompt = e.LastPrompt
				case "user", "assistant":
					if e.IsSidechain {
						break
					}
					if e.Cwd != "" {
						t.cwd = e.Cwd
					}
					for i, b := range blocks(e.Message.Content) {
						id := fmt.Sprintf("%s/%d", e.UUID, i)
						switch {
						case e.Type == "user" && b.Type == "text" && strings.HasPrefix(b.Text, "[Request interrupted"):
							t.midTurn = false // the turn ended without an end_turn
							t.unanswered = false
						case e.Type == "user" && b.Type == "text" && !e.IsMeta && !strings.HasPrefix(strings.TrimSpace(b.Text), "<"):
							t.messages = append(t.messages, Message{id, "user", b.Text})
							t.unanswered = true
							if t.prompt == "" {
								t.prompt = b.Text
							}
						case e.Type == "assistant" && b.Type == "text" && strings.TrimSpace(b.Text) != "":
							t.messages = append(t.messages, Message{id, "assistant", b.Text})
						case e.Type == "assistant" && b.Type == "tool_use":
							p.lastTool = toolSummary(b)
							t.messages = append(t.messages, Message{id, "tool", p.lastTool})
							switch b.Name {
							case "TodoWrite":
								var in struct {
									Todos []struct{ Content, ActiveForm, Status string }
								}
								json.Unmarshal(b.Input, &in)
								p.todos = nil
								for _, td := range in.Todos {
									p.todos = append(p.todos, task{td.Content, td.ActiveForm, td.Status})
								}
							case "TaskCreate":
								var in struct{ Subject, ActiveForm string }
								json.Unmarshal(b.Input, &in)
								id := strconv.Itoa(len(p.taskOrder) + 1)
								tasks[id] = &task{in.Subject, in.ActiveForm, "pending"}
								p.taskOrder = append(p.taskOrder, id)
							case "TaskUpdate":
								var in struct {
									TaskID     string `json:"taskId"`
									Status     string
									ActiveForm string
								}
								json.Unmarshal(b.Input, &in)
								if tk := tasks[in.TaskID]; tk != nil {
									if in.Status != "" {
										tk.status = in.Status
									}
									if in.ActiveForm != "" {
										tk.active = in.ActiveForm
									}
								}
							}
						}
					}
					if e.Type == "assistant" {
						if m := e.Message.Model; m != "" && !strings.HasPrefix(m, "<") { // not "<synthetic>"
							t.model = modelName(m)
						}
						t.unanswered = false
						t.midTurn = e.Message.StopReason != "end_turn"
					}
				}
			}
		}
		if err != nil {
			break
		}
	}
}

// result derives progress from what's been fed so far.
func (p *parser) result() transcript {
	t := p.t
	t.messages = t.messages[:len(t.messages):len(t.messages)] // later feeds mustn't write into this copy
	todos := append([]task(nil), p.todos...)
	for _, id := range p.taskOrder {
		if p.tasks[id].status != "deleted" {
			todos = append(todos, *p.tasks[id])
		}
	}
	t.total = len(todos)
	t.todos = nil
	for _, td := range todos {
		text := td.subject
		if td.status == "in_progress" && td.active != "" {
			text = td.active
		}
		t.todos = append(t.todos, Todo{text, td.status})
	}
	for _, td := range todos {
		switch td.status {
		case "completed":
			t.done++
		case "in_progress":
			if t.activity == "" {
				t.activity = td.active
				if t.activity == "" {
					t.activity = td.subject
				}
			}
		}
	}
	if t.activity == "" {
		t.activity = p.lastTool
	}
	return t
}

func blocks(raw json.RawMessage) []block {
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return []block{{Type: "text", Text: s}}
	}
	var bs []block
	json.Unmarshal(raw, &bs)
	return bs
}

// toolSummary is the one-line label the app shows for a tool call.
func toolSummary(b block) string {
	var in map[string]any
	json.Unmarshal(b.Input, &in)
	str := func(k string) string { s, _ := in[k].(string); return firstLine(s) }
	switch {
	case str("description") != "":
		return b.Name + ": " + str("description")
	case str("file_path") != "":
		return b.Name + " " + filepath.Base(str("file_path"))
	case str("command") != "":
		return b.Name + ": " + str("command")
	case str("pattern") != "":
		return b.Name + " " + str("pattern")
	case str("subject") != "":
		return b.Name + ": " + str("subject")
	}
	return b.Name
}

func firstLine(s string) string {
	s, _, _ = strings.Cut(strings.TrimSpace(s), "\n")
	if r := []rune(s); len(r) > 120 {
		s = string(r[:120]) + "…"
	}
	return s
}
