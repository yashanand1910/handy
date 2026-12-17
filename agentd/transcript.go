package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

type Message struct {
	ID   string `json:"id"`   // stable: the transcript line's uuid, plus the block's index
	Role string `json:"role"` // user | assistant | tool
	Text string `json:"text"`
	At   int64  `json:"at,omitempty"` // when it was written, unix seconds (a tool step: when it started)
	// Thread: the thread it's in (threads.go): yours, or Claude's answer or ask to it. ""
	// for everything else (Claude's working notes, tools) and for a session without threads
	Thread string `json:"thread,omitempty"`
	Kind   string `json:"kind,omitempty"` // answer | ask: Claude's, sent to a thread
	// An ask's questions, with their choices
	Questions []Question `json:"questions,omitempty"`
}

// transcript is what agentd needs from ~/.claude/projects/<cwd>/<id>.jsonl.
type transcript struct {
	cwd, title, prompt, activity string
	model                        string // of the latest reply, e.g. "Fable 5.2"
	modelID                      string // and its id, e.g. claude-fable-5-2, chatgpt/gpt-6.3-astra
	done, total                  int
	todos                        []Todo
	background                   []bgTask // tasks it left running in the background, oldest first
	midTurn                      bool     // the last assistant message didn't end the turn
	unanswered                   bool     // your last message has no reply yet (nor was it interrupted)
	threads                      int      // how many threads your messages are in
	messages                     []Message
	mod                          time.Time
	turnStart                    time.Time // when the latest turn began: your message, or what woke it
	refs                         []string  // what it mentions that has a status (see refs.go), newest first; "+" before what you mentioned
	// apiErr: the turn ended on an API error (a usage limit, a 429, no credit) with nothing
	// since but more errors; nil once a reply or a message from you follows it
	apiErr *apiError
}

// apiError is the error Claude Code ended a turn with, after its own retries: it writes it as
// a reply of its own ("<synthetic>", isApiErrorMessage).
type apiError struct {
	id     string // its message id
	kind   string // limit (a usage or rate limit) | credit (OpenRouter's ran out) | "" (any other error)
	model  string // the model that refused
	at     time.Time
	status int
}

// The gateway names the model that failed: "model group 'claude-opus-5-5' failed"
var failedModel = regexp.MustCompile(`model group '([^']+)'`)

// classify says which errors only waiting (or another model) gets past.
func (e *apiError) classify(code, text string) {
	switch {
	case e.status == 402 || strings.Contains(text, "credits"):
		e.kind = "credit"
	case code == "rate_limit" || e.status == 429 || strings.Contains(text, chatgptLimitCode) ||
		strings.Contains(text, "usage limit") || strings.Contains(text, "session limit"):
		e.kind = "limit"
	}
	if m := failedModel.FindStringSubmatch(text); m != nil {
		e.model = m[1]
	}
}

type entry struct {
	Type        string    `json:"type"`
	UUID        string    `json:"uuid"`
	IsMeta      bool      `json:"isMeta"`
	IsSidechain bool      `json:"isSidechain"`
	IsCompact   bool      `json:"isCompactSummary"` // Claude Code's summary after compacting: not yours
	Cwd         string    `json:"cwd"`
	AITitle     string    `json:"aiTitle"`
	CustomTitle string    `json:"customTitle"`
	LastPrompt  string    `json:"lastPrompt"`
	Timestamp   time.Time `json:"timestamp"`
	IsAPIError  bool      `json:"isApiErrorMessage"`
	// The error's code on an API error reply ("rate_limit"); an object on other lines, hence raw
	ErrorCode json.RawMessage `json:"error"`
	APIStatus int             `json:"apiErrorStatus"`
	Message   struct {
		Content    json.RawMessage `json:"content"`
		StopReason string          `json:"stop_reason"`
		Model      string          `json:"model"`
	} `json:"message"`
}

type block struct {
	Type      string          `json:"type"`
	Text      string          `json:"text"`
	Name      string          `json:"name"`
	Input     json.RawMessage `json:"input"`
	ID        string          `json:"id"`          // of a tool_use
	ToolUseID string          `json:"tool_use_id"` // of a tool_result
	Content   json.RawMessage `json:"content"`     // of a tool_result
}

// bgTask is a background command, monitor or agent the session started and is waiting on.
type bgTask struct {
	label string
	until time.Time // its timeout: past it, it's gone even if nothing says so
}

// runningBackground is what it's still waiting on.
func (t transcript) runningBackground(now time.Time) []string {
	var out []string
	for _, b := range t.background {
		if now.Before(b.until) {
			out = append(out, b.label)
		}
	}
	return out
}

var (
	// A tool's result when it started a task in the background: the task's id
	// (a command that outran its timeout is moved there too, after what it printed so far: the
	// last such line is Claude Code's)
	launched = regexp.MustCompile(`(?m)^(?:Command running in background with ID: |Command did not complete within its \d+s timeout and was moved to the background \(ID: |Monitor started \(task |Async agent launched successfully\.[\s\S]*?agentId: )([A-Za-z0-9_-]+)`)
	// Claude Code telling the session a task ended
	notification = regexp.MustCompile(`<task-notification>([\s\S]*?)</task-notification>`)
	notifiedID   = regexp.MustCompile(`<task-id>([A-Za-z0-9_-]+)</task-id>`)
	ended        = regexp.MustCompile(`<status>(?:completed|failed|killed|stopped)</status>`)
)

// backgroundLaunch is the task a tool call may start in the background, if any: what it's
// for, and how long it can run.
func backgroundLaunch(b block) (bgTask, bool) {
	var in struct {
		Description string `json:"description"`
		Background  *bool  `json:"run_in_background"`
		Timeout     int    `json:"timeout"`
		TimeoutMS   int    `json:"timeout_ms"`
	}
	json.Unmarshal(b.Input, &in)
	label := firstLine(in.Description)
	if label == "" {
		label = toolSummary(b)
	}
	ms := func(v, def, max int) time.Duration {
		if v <= 0 {
			v = def
		}
		return time.Duration(min(v, max)) * time.Millisecond
	}
	switch b.Name {
	case "Bash":
		if in.Background != nil && *in.Background {
			return bgTask{label, time.Time{}.Add(ms(in.Timeout, 1_800_000, 7_200_000))}, true
		}
		// Any other command goes to the background if it outruns its timeout; its result says
		return bgTask{label, time.Time{}.Add(30 * time.Minute)}, true
	case "Monitor":
		return bgTask{label, time.Time{}.Add(ms(in.TimeoutMS, 300_000, 3_600_000))}, true
	case "Agent", "Task":
		return bgTask{label, time.Time{}.Add(4 * time.Hour)}, true // its result says if it went to the background
	}
	return bgTask{}, false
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
	launches  map[string]bgTask // tool calls that may start a background task, by tool_use id
	bg        map[string]bgTask // running background tasks, by task id
	bgOrder   []string
	offset    int64           // bytes consumed: complete lines only
	bash      map[string]bool // gh pr/issue create calls, whose result prints what they made, by tool_use id
	refs      map[string]int  // each reference's latest mention, by order of mention
	// The thread your message that started this turn is in, whether the turn has answered
	// into a thread, and its latest working note: a turn you started that ends with no
	// answer has that note as its answer, so it can't be lost among the notes
	turnThread string
	threads    map[string]bool // the threads seen so far
	answered   bool
	lastNote   int
	yours      map[string]bool // references you mentioned (not only Claude or a command)
	seq        int
}

// mention notes the references in a text: in what you wrote all kinds, in a command's
// output only full links.
func (p *parser) mention(text string, linksOnly, you bool) {
	if p.refs == nil {
		p.refs, p.yours = map[string]int{}, map[string]bool{}
	}
	for _, r := range findRefs(text, linksOnly) {
		p.seq++
		p.refs[r] = p.seq
		if you {
			p.yours[r] = true
		}
	}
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
	if p.launches == nil {
		p.launches, p.bg = map[string]bgTask{}, map[string]bgTask{}
	}
	for {
		line, err := r.ReadBytes('\n')
		if err != nil && len(line) > 0 {
			var probe entry // a final line without its newline counts only if it's whole JSON
			if json.Unmarshal(line, &probe) != nil {
				break
			}
		}
		p.offset += int64(len(line))
		if len(line) > 0 && bytes.Contains(line, []byte("<task-notification>")) {
			for _, n := range notification.FindAllSubmatch(line, -1) {
				if id := notifiedID.FindSubmatch(n[1]); id != nil && ended.Match(n[1]) {
					delete(p.bg, string(id[1]))
				}
			}
		}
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
					_, t.prompt = unwrapThread(e.LastPrompt)
				case "user", "assistant":
					if e.IsSidechain || e.IsCompact {
						break
					}
					if e.Cwd != "" {
						t.cwd = e.Cwd
					}
					at := e.Timestamp.Unix()
					if e.Timestamp.IsZero() {
						at = 0
					}
					for i, b := range blocks(e.Message.Content) {
						id := fmt.Sprintf("%s/%d", e.UUID, i)
						// Anything said to it that isn't a tool's result starts a turn: your
						// message, or a background task reporting back
						// (not one that lands in the middle of a turn)
						if e.Type == "user" && b.Type == "text" && !t.midTurn && !strings.HasPrefix(b.Text, "[Request interrupted") {
							t.turnStart = e.Timestamp
							p.turnThread, p.answered, p.lastNote = "", false, -1
						}
						thread, text := "", b.Text
						if e.Type == "user" && b.Type == "text" {
							thread, text = unwrapThread(b.Text)
							if thread != "" {
								p.turnThread = thread
								if p.threads == nil {
									p.threads = map[string]bool{}
								}
								p.threads[thread] = true
								t.threads = len(p.threads)
							}
						}
						switch {
						case e.Type == "user" && b.Type == "text" && strings.HasPrefix(b.Text, "[Request interrupted"):
							t.midTurn = false // the turn ended without an end_turn
							t.unanswered = false
						case e.Type == "user" && b.Type == "text" && !e.IsMeta && (thread != "" || !strings.HasPrefix(strings.TrimSpace(b.Text), "<")):
							t.messages = append(t.messages, Message{ID: id, Role: "user", Text: text, At: at, Thread: thread})
							p.mention(text, false, true)
							t.unanswered = true
							t.apiErr = nil // you asked again: whatever stopped it is up to this turn
							if t.prompt == "" {
								t.prompt = text
							}
						case e.Type == "assistant" && b.Type == "text" && e.IsAPIError:
							// Claude Code's own line, not Claude's: the app shows it as an error
							t.messages = append(t.messages, Message{ID: id, Role: "error", Text: b.Text, At: at})
							var code string
							json.Unmarshal(e.ErrorCode, &code)
							ae := &apiError{id: id, model: t.modelID, at: e.Timestamp, status: e.APIStatus}
							ae.classify(code, b.Text)
							t.apiErr = ae
						case e.Type == "assistant" && b.Type == "text" && strings.TrimSpace(b.Text) != "":
							t.messages = append(t.messages, Message{ID: id, Role: "assistant", Text: b.Text, At: at})
							p.lastNote = len(t.messages) - 1
							// Not mentioned: Claude names tickets as examples, in reports and
							// explanations. What a session is about is what you say and what it does
						case e.Type == "user" && b.Type == "tool_result":
							if p.bash[b.ToolUseID] {
								delete(p.bash, b.ToolUseID)
								out := resultText(b.Content)
								p.mention(out[:min(len(out), 8<<10)], true, false)
							}
							if l, ok := p.launches[b.ToolUseID]; ok {
								delete(p.launches, b.ToolUseID)
								if all := launched.FindAllStringSubmatch(resultText(b.Content), -1); all != nil {
									id := all[len(all)-1][1]
									p.bg[id] = l
									p.bgOrder = append(p.bgOrder, id)
								}
							}
						case e.Type == "assistant" && b.Type == "tool_use":
							if m, ok := toolMessage(b, id, at); ok { // an answer or ask: it goes in its thread, not the steps
								t.messages = append(t.messages, m)
								p.answered = true
								break
							}
							if l, ok := backgroundLaunch(b); ok {
								at := e.Timestamp
								if at.IsZero() {
									at = time.Now()
								}
								l.until = at.Add(l.until.Sub(time.Time{}))
								p.launches[b.ID] = l
							}
							if b.Name == "TaskStop" {
								var in struct {
									TaskID string `json:"task_id"`
								}
								json.Unmarshal(b.Input, &in)
								delete(p.bg, in.TaskID)
							}
							if b.Name == "Bash" {
								var in struct{ Command string }
								json.Unmarshal(b.Input, &in)
								refs, creates := actedOn(in.Command)
								if p.refs == nil {
									p.refs, p.yours = map[string]int{}, map[string]bool{}
								}
								for _, r := range refs {
									p.seq++
									p.refs[r] = p.seq
								}
								if creates { // gh pr create prints the PR it made
									if p.bash == nil {
										p.bash = map[string]bool{}
									}
									p.bash[b.ID] = true
								}
							}
							p.lastTool = toolSummary(b)
							t.messages = append(t.messages, Message{ID: id, Role: "tool", Text: p.lastTool, At: at})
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
							t.model, t.modelID = modelName(m), m
							t.apiErr = nil // a real reply: it got through
						}
						t.unanswered = false
						// An API error ends the turn, though it says stop_sequence: read as
						// mid-turn, it held every reply in the queue for good
						t.midTurn = e.Message.StopReason != "end_turn" && !e.IsAPIError
						if !t.midTurn && !p.answered && p.turnThread != "" && p.lastNote >= 0 && p.lastNote < len(t.messages) {
							// A copy: earlier results share the old array, and readers use them unlocked
							msgs := append([]Message(nil), t.messages...)
							msgs[p.lastNote].Thread, msgs[p.lastNote].Kind = p.turnThread, "answer"
							t.messages = msgs
						}
						if !t.midTurn {
							p.turnThread, p.lastNote = "", -1
						}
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
	t.refs = make([]string, 0, len(p.refs))
	for r := range p.refs {
		t.refs = append(t.refs, r)
	}
	sort.Slice(t.refs, func(i, j int) bool { return p.refs[t.refs[i]] > p.refs[t.refs[j]] })
	t.refs = t.refs[:min(len(t.refs), 16)]
	for i, r := range t.refs {
		if p.yours[r] {
			t.refs[i] = "+" + r
		}
	}
	t.background = nil
	for _, id := range p.bgOrder {
		if b, ok := p.bg[id]; ok {
			t.background = append(t.background, b)
		}
	}
	return t
}

// resultText is a tool result's text, whether it's a string or text blocks.
func resultText(raw json.RawMessage) string {
	var parts []string
	for _, b := range blocks(raw) {
		parts = append(parts, b.Text)
	}
	return strings.Join(parts, "\n")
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
