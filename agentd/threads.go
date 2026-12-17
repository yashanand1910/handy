package main

import (
	"bufio"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
)

// Threads: a session is one Claude context holding all its work, and you talk to it in
// threads. Each of your messages goes in wrapped in its thread's tag; Claude replies into a
// thread with the handy MCP server's answer and ask tools (`agentd mcp`, run by the hosted
// claude). Only those reach the thread: the text it writes between tools is its working
// notes, shown in the session's activity. The transcript is the only record: threads are
// read back out of it (transcript.go).

const threadsPrompt = `# Handy threads
The user can talk to you from the Handy app in threads: such a message arrives as <thread id="…">…</thread>. All threads share this one session, so you see every thread and all your work. A message without the tag comes from a plain chat: reply to it in text as usual.
For a thread, the user reads only what you send with the handy tools, in that thread:
- mcp__handy__answer: what they must see: the result, a decision you made, a blocker. Complete and self-contained, sent once the thread's request is done (or can't go on), never progress updates or repeats. It's what waits for them, so a later answer must not hide an earlier one that still matters: say everything it needs.
- mcp__handy__ask: a decision or information only they can give, with 2-4 short options (none when they must type it). Only when their answer is the one thing that work waits on: nothing it depends on still running in the background. Then go on with work that doesn't depend on it, or end your turn; never assume the answer.
Text outside these tools is your working notes, which they don't read: a few words at most, or nothing, and never a copy of what you sent. Put long work in background tasks so other threads get answers quickly, and reply in the thread a request came from.`

var threadID = regexp.MustCompile(`^[A-Za-z0-9_-]{1,32}$`)

var threadTag = regexp.MustCompile(`^<thread id="([A-Za-z0-9_-]{1,32})">\n?([\s\S]*?)\n?</thread>\s*$`)

// wrapThread is your message as Claude gets it: in its thread's tag.
func wrapThread(thread, text string) string {
	if thread == "" {
		return text
	}
	return `<thread id="` + thread + `">` + "\n" + text + "\n</thread>"
}

// unwrapThread splits a message from you into its thread and text ("" and the text as is
// when it isn't in a thread).
func unwrapThread(text string) (thread, body string) {
	if m := threadTag.FindStringSubmatch(strings.TrimSpace(text)); m != nil {
		return m[1], m[2]
	}
	return "", text
}

// newThreadID is a short id for a thread: a few tokens in every message of it.
func newThreadID() string {
	const abc = "abcdefghijkmnpqrstuvwxyz23456789"
	b := make([]byte, 5)
	rand.Read(b)
	for i := range b {
		b[i] = abc[int(b[i])%len(abc)]
	}
	return string(b)
}

// The handy tools, as the hosted claude names them.
const (
	answerTool = "mcp__handy__answer"
	askTool    = "mcp__handy__ask"
)

// mcpConfig is claude's --mcp-config: agentd itself serves the handy tools.
func mcpConfig() string {
	bin, _ := os.Executable()
	b, _ := json.Marshal(map[string]any{"mcpServers": map[string]any{"handy": map[string]any{"command": bin, "args": []string{"mcp"},
		"alwaysLoad": true}}}) // in the prompt from the start: no tool search first
	return string(b)
}

var mcpTools = []map[string]any{
	{
		"name":        "answer",
		"_meta":       map[string]any{"anthropic/alwaysLoad": true},
		"description": "Send the user what they must see in a thread: a result, a decision you made, a blocker. It stays waiting for them until they read it.",
		"inputSchema": map[string]any{
			"type": "object",
			"properties": map[string]any{
				"thread": map[string]any{"type": "string", "description": "The thread's id"},
				"text":   map[string]any{"type": "string", "description": "Markdown, complete on its own"},
			},
			"required": []string{"thread", "text"},
		},
	},
	{
		"name":        "ask",
		"_meta":       map[string]any{"anthropic/alwaysLoad": true},
		"description": "Ask the user in a thread for a decision or information only they can give. Their answer comes later as a message in that thread.",
		"inputSchema": map[string]any{
			"type": "object",
			"properties": map[string]any{
				"thread": map[string]any{"type": "string", "description": "The thread's id"},
				"text":   map[string]any{"type": "string", "description": "Optional context before the questions, in Markdown"},
				"questions": map[string]any{"type": "array", "items": map[string]any{
					"type": "object",
					"properties": map[string]any{
						"question": map[string]any{"type": "string", "description": "The question, in one short sentence"},
						"options":  map[string]any{"type": "array", "items": map[string]any{"type": "string"}, "description": "2-4 short answers; none when they must type it"},
						"multi":    map[string]any{"type": "boolean", "description": "Several options can be picked together"},
					},
					"required": []string{"question"},
				}},
			},
			"required": []string{"thread", "questions"},
		},
	},
}

// runMCP serves the handy tools to a hosted claude over stdio (MCP's JSON-RPC, a message a
// line). The calls themselves are the record: agentd reads them from the transcript.
func runMCP() {
	in := bufio.NewScanner(os.Stdin)
	in.Buffer(make([]byte, 1<<20), 16<<20)
	out := json.NewEncoder(os.Stdout)
	for in.Scan() {
		var req struct {
			ID     json.RawMessage `json:"id"`
			Method string          `json:"method"`
			Params struct {
				ProtocolVersion string          `json:"protocolVersion"`
				Name            string          `json:"name"`
				Arguments       json.RawMessage `json:"arguments"`
			} `json:"params"`
		}
		if json.Unmarshal(in.Bytes(), &req) != nil || req.ID == nil {
			continue // a notification
		}
		var result any = map[string]any{}
		switch req.Method {
		case "initialize":
			result = map[string]any{"protocolVersion": req.Params.ProtocolVersion, "capabilities": map[string]any{"tools": map[string]any{}},
				"serverInfo": map[string]any{"name": "handy", "version": "1"}}
		case "tools/list":
			result = map[string]any{"tools": mcpTools}
		case "tools/call":
			var a struct {
				Thread, Text string
				Questions    []json.RawMessage
			}
			json.Unmarshal(req.Params.Arguments, &a)
			text, bad := "Sent: it waits in the thread for the user.", false
			switch {
			case a.Thread == "":
				text, bad = "Give the thread's id.", true
			case req.Params.Name == "answer" && strings.TrimSpace(a.Text) == "":
				text, bad = "Give the text.", true
			case req.Params.Name == "ask" && len(a.Questions) == 0:
				text, bad = "Give at least one question.", true
			case req.Params.Name == "ask":
				text = "Asked. Their answer comes as a message in that thread; don't assume it."
			}
			result = map[string]any{"content": []map[string]string{{"type": "text", "text": text}}, "isError": bad}
		case "ping":
		default:
			out.Encode(map[string]any{"jsonrpc": "2.0", "id": req.ID, "error": map[string]any{"code": -32601, "message": "unknown method"}})
			continue
		}
		out.Encode(map[string]any{"jsonrpc": "2.0", "id": req.ID, "result": result})
	}
}

// toolMessage is an answer or ask tool call as the message it puts in its thread.
func toolMessage(b block, id string, at int64) (Message, bool) {
	var in struct {
		Thread, Text string
		Questions    []struct {
			Question string
			Options  []string
			Multi    bool
		}
	}
	json.Unmarshal(b.Input, &in)
	switch b.Name {
	case answerTool:
		return Message{ID: id, Role: "assistant", Text: in.Text, At: at, Thread: in.Thread, Kind: "answer"}, true
	case askTool:
		m := Message{ID: id, Role: "assistant", Text: in.Text, At: at, Thread: in.Thread, Kind: "ask", Questions: []Question{}}
		for _, q := range in.Questions {
			opts := q.Options
			if opts == nil {
				opts = []string{}
			}
			m.Questions = append(m.Questions, Question{Question: q.Question, Options: opts, Multi: q.Multi})
		}
		return m, true
	}
	return Message{}, false
}

// inThread says a message belongs in a thread's view: your messages in it, and Claude's
// answers and asks to it.
func inThread(m Message, thread string) bool {
	return m.Thread == thread && (m.Role == "user" || m.Kind == "answer" || m.Kind == "ask")
}

func threadMessages(msgs []Message, thread string) []Message {
	var out []Message
	for _, m := range msgs {
		if inThread(m, thread) {
			out = append(out, m)
		}
	}
	return out
}

// Thread is one thread, for the session's list.
type Thread struct {
	ID      string `json:"id"`
	Title   string `json:"title"`   // the first line of your first message in it
	Last    string `json:"last"`    // the newest message's id
	Text    string `json:"text"`    // and its first line (an ask's: its first question)
	Role    string `json:"role"`    // user | assistant: whose it is
	Kind    string `json:"kind"`    // answer | ask, when it's Claude's
	Updated int64  `json:"updated"` // when it was written, unix seconds
	Count   int    `json:"count"`
	Closed  bool   `json:"closed,omitempty"`
}

func threadList(session string, msgs []Message) []Thread {
	byID := map[string]*Thread{}
	var order []string
	for _, m := range msgs {
		if m.Thread == "" || !inThread(m, m.Thread) {
			continue
		}
		t := byID[m.Thread]
		if t == nil {
			t = &Thread{ID: m.Thread}
			byID[m.Thread] = t
			order = append(order, m.Thread)
		}
		if t.Title == "" && m.Role == "user" {
			t.Title = firstLine(m.Text)
		}
		t.Last, t.Role, t.Kind, t.Updated = m.ID, m.Role, m.Kind, m.At
		t.Text = firstLine(m.Text)
		if m.Kind == "ask" && len(m.Questions) > 0 {
			t.Text = m.Questions[0].Question
		}
		t.Count++
	}
	closed := closedThreads(session)
	out := make([]Thread, 0, len(order))
	for _, id := range order {
		t := byID[id]
		if t.Title == "" {
			t.Title = t.Text
		}
		t.Closed = closed[id] == t.Last // anything new in it since opens it again
		out = append(out, *t)
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].Updated > out[j].Updated })
	return out
}

// openAsk is what a threaded session waits on you for: the first question of the newest
// ask that no message from you has followed in its thread.
func openAsk(msgs []Message) string {
	answered := map[string]bool{}
	for i := len(msgs) - 1; i >= 0; i-- {
		m := msgs[i]
		switch {
		case m.Thread == "":
		case m.Role == "user":
			answered[m.Thread] = true
		case m.Kind == "ask" && !answered[m.Thread] && len(m.Questions) > 0:
			return m.Questions[0].Question
		}
	}
	return ""
}

func (d *daemon) handleThreads(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	writeJSON(w, threadList(id, readTranscript(id).messages))
}

// Closed threads, per session, each with its newest message when it was closed: the app
// tucks them away. Claude isn't told (it costs nothing): a message since opens it again.
var (
	threadsFile = filepath.Join(home, ".local/state/agentd/threads.json")
	threadsMu   sync.Mutex
)

func closedThreads(session string) map[string]string {
	threadsMu.Lock()
	defer threadsMu.Unlock()
	var all map[string]map[string]string
	json.Unmarshal([]byte(readFile(threadsFile)), &all)
	return all[session]
}

func (d *daemon) handleCloseThread(w http.ResponseWriter, r *http.Request) {
	body, _ := decode(r)
	session, thread := r.PathValue("id"), r.PathValue("thread")
	last := ""
	if msgs := threadMessages(readTranscript(session).messages, thread); len(msgs) > 0 {
		last = msgs[len(msgs)-1].ID
	}
	threadsMu.Lock()
	defer threadsMu.Unlock()
	var all map[string]map[string]string
	json.Unmarshal([]byte(readFile(threadsFile)), &all)
	if all == nil {
		all = map[string]map[string]string{}
	}
	if all[session] == nil {
		all[session] = map[string]string{}
	}
	if body["Closed"] == "true" && last != "" {
		all[session][thread] = last
	} else {
		delete(all[session], thread)
	}
	b, _ := json.Marshal(all)
	os.MkdirAll(filepath.Dir(threadsFile), 0o700)
	if err := os.WriteFile(threadsFile, b, 0o600); err != nil {
		http.Error(w, fmt.Sprint("cannot save: ", err), http.StatusInternalServerError)
		return
	}
	writeJSON(w, map[string]bool{"ok": true})
}
