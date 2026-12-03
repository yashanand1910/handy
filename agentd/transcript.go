package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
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
	done, total                  int
	midTurn                      bool // the last assistant message didn't end the turn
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
	} `json:"message"`
}

type block struct {
	Type  string          `json:"type"`
	Text  string          `json:"text"`
	Name  string          `json:"name"`
	Input json.RawMessage `json:"input"`
}

type task struct{ subject, active, status string }

var (
	cacheMu sync.Mutex
	cache   = map[string]cached{}
)

type cached struct {
	size int64
	mod  time.Time
	t    transcript
}

func transcriptPath(id string) string {
	if strings.ContainsAny(id, "/*?[") {
		return ""
	}
	m, _ := filepath.Glob(filepath.Join(home, ".claude/projects/*", id+".jsonl"))
	if len(m) == 0 {
		return ""
	}
	return m[0]
}

// readTranscript parses a session's transcript, reusing the last parse while the file is unchanged.
func readTranscript(id string) transcript {
	path := transcriptPath(id)
	st, err := os.Stat(path)
	if path == "" || err != nil {
		return transcript{}
	}
	cacheMu.Lock()
	c, ok := cache[path]
	cacheMu.Unlock()
	if ok && c.size == st.Size() && c.mod.Equal(st.ModTime()) {
		return c.t
	}
	f, err := os.Open(path)
	if err != nil {
		return transcript{}
	}
	defer f.Close()
	t := parseTranscript(bufio.NewReaderSize(f, 1<<20))
	t.mod = st.ModTime()
	cacheMu.Lock()
	cache[path] = cached{st.Size(), st.ModTime(), t}
	cacheMu.Unlock()
	return t
}

func parseTranscript(r *bufio.Reader) transcript {
	var t transcript
	var todos []task            // TodoWrite replaces the whole list
	tasks := map[string]*task{} // TaskCreate/TaskUpdate edit it by id
	var taskOrder []string
	lastTool := ""
	for {
		line, err := r.ReadBytes('\n')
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
						case e.Type == "user" && b.Type == "text" && !e.IsMeta && !strings.HasPrefix(strings.TrimSpace(b.Text), "<"):
							t.messages = append(t.messages, Message{id, "user", b.Text})
							if t.prompt == "" {
								t.prompt = b.Text
							}
						case e.Type == "assistant" && b.Type == "text" && strings.TrimSpace(b.Text) != "":
							t.messages = append(t.messages, Message{id, "assistant", b.Text})
						case e.Type == "assistant" && b.Type == "tool_use":
							lastTool = toolSummary(b)
							t.messages = append(t.messages, Message{id, "tool", lastTool})
							switch b.Name {
							case "TodoWrite":
								var in struct {
									Todos []struct{ Content, ActiveForm, Status string }
								}
								json.Unmarshal(b.Input, &in)
								todos = todos[:0]
								for _, td := range in.Todos {
									todos = append(todos, task{td.Content, td.ActiveForm, td.Status})
								}
							case "TaskCreate":
								var in struct{ Subject, ActiveForm string }
								json.Unmarshal(b.Input, &in)
								id := strconv.Itoa(len(taskOrder) + 1)
								tasks[id] = &task{in.Subject, in.ActiveForm, "pending"}
								taskOrder = append(taskOrder, id)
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
						t.midTurn = e.Message.StopReason != "end_turn"
					}
				}
			}
		}
		if err != nil {
			break
		}
	}

	for _, id := range taskOrder {
		if tasks[id].status != "deleted" {
			todos = append(todos, *tasks[id])
		}
	}
	t.total = len(todos)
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
		t.activity = lastTool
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
