package main

import (
	"bufio"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"
)

// Hosted sessions: agentd runs Claude Code itself, one `agentd host` process per session.
// The host owns claude's stdin and stdout (stream-json, the Agent SDK's protocol), so a
// session doesn't depend on any window: handy.nvim, the app and agentd all reach it through
// the host's socket. Hosts start with setsid, so restarting agentd leaves them running.

var hostDir = filepath.Join(home, ".local/state/agentd/hosts")

func hostSocket(id string) string { return filepath.Join(hostDir, id+".sock") }

// Choice is one answer to a permission prompt.
type Choice struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}

// hostView is what a host says about its session.
type hostView struct {
	Status string   `json:"status"` // working | waiting | idle
	Model  string   `json:"model,omitempty"`
	Effort string   `json:"effort,omitempty"` // chosen here (low ... max); "" for the settings' default
	Permit []Choice `json:"permit,omitempty"` // answers to the open permission prompt
	Ask    string   `json:"ask,omitempty"`    // what it asks permission for, e.g. "Allow Bash: git push?"
	Panes  []string `json:"panes,omitempty"`  // tmux panes of the nvims watching it, newest first
}

// hostCmd is one line a client sends a host. Each gets {"ok":true} or {"error":...} back.
type hostCmd struct {
	Send      string `json:"send,omitempty"`
	Interrupt bool   `json:"interrupt,omitempty"`
	Model     string `json:"model,omitempty"`
	Effort    string `json:"effort,omitempty"` // low | medium | high | xhigh | max
	Permit    string `json:"permit,omitempty"` // allow | always | deny
	Close     bool   `json:"close,omitempty"`
	Watch     bool   `json:"watch,omitempty"` // keep the connection, and stream state and live text
	Pane      string `json:"pane,omitempty"`  // a watcher's tmux pane, for the app's Jump in
}

// hostMsg is one line a host sends: its state (first, and on every change to a watcher),
// the reply being written (live), or the answer to a command.
type hostMsg struct {
	State *hostView `json:"state,omitempty"`
	Live  *string   `json:"live,omitempty"`
	OK    bool      `json:"ok,omitempty"`
	Error string    `json:"error,omitempty"`
}

// claudeArgs runs claude in auto mode (Grep and Glob opted back in, no AskUserQuestion:
// its answers can't come through a permission prompt), inside an interactive shell
// (shell()) so it has the same environment as a terminal: the login token and API keys
// the shell's rc file exports. claude by its full path: a non-login bash lacks ~/.local/bin.
func claudeArgs(id string, resume bool, model string) []string {
	args := []string{"-ic", `exec "$@"`, "zsh", claudeBin(), "-p",
		"--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
		"--permission-prompt-tool", "stdio", "--permission-mode", "auto",
		"--allowedTools", "Grep,Glob", "--disallowedTools", "AskUserQuestion"}
	if resume {
		args = append(args, "--resume", id)
	} else {
		args = append(args, "--session-id", id)
	}
	if model != "" && model != "default" {
		args = append(args, "--model", model)
	}
	return args
}

// newSessionID is a fresh session id (a v4 UUID, as Claude Code's own).
func newSessionID() string {
	b := make([]byte, 16)
	rand.Read(b)
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:])
}

// --- agentd's side ---

// startHost starts a session's host (new, or resuming its transcript) and waits for its
// socket. A host already running for it is left alone.
func startHost(id, cwd string, resume bool, model string) error {
	if _, ok := hostedView(id); ok {
		return nil
	}
	os.MkdirAll(hostDir, 0o700)
	logf, err := os.OpenFile(filepath.Join(hostDir, id+".log"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return err
	}
	defer logf.Close()
	self, _ := os.Executable()
	mode := "new"
	if resume {
		mode = "resume"
	}
	cmd := exec.Command(self, "host", id, cwd, mode, model)
	cmd.Dir, cmd.Stdout, cmd.Stderr = cwd, logf, logf
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		return err
	}
	go cmd.Wait() // reaped here while agentd lives; by init after a restart
	for deadline := time.Now().Add(15 * time.Second); time.Now().Before(deadline); time.Sleep(100 * time.Millisecond) {
		if _, ok := hostedView(id); ok {
			scanCache.expire()
			return nil
		}
	}
	return errors.New("the session didn't start in time")
}

// hostDial connects to a session's host and reads the state it opens with.
func hostDial(id string) (net.Conn, *bufio.Reader, hostView, error) {
	c, err := net.DialTimeout("unix", hostSocket(id), time.Second)
	if err != nil {
		return nil, nil, hostView{}, err
	}
	c.SetDeadline(time.Now().Add(2 * time.Second))
	r := bufio.NewReaderSize(c, 1<<16)
	var m hostMsg
	line, err := r.ReadBytes('\n')
	if err == nil {
		err = json.Unmarshal(line, &m)
	}
	if err != nil || m.State == nil {
		c.Close()
		return nil, nil, hostView{}, fmt.Errorf("host: %v", err)
	}
	c.SetDeadline(time.Time{})
	return c, r, *m.State, nil
}

// hostedView is a hosted session's state; false if no host runs it.
func hostedView(id string) (hostView, bool) {
	if _, err := os.Stat(hostSocket(id)); err != nil {
		return hostView{}, false
	}
	c, _, v, err := hostDial(id)
	if err != nil {
		return hostView{}, false
	}
	c.Close()
	return v, true
}

// hostDo sends a session's host one command and waits for its answer.
func hostDo(id string, cmd hostCmd) error {
	c, r, _, err := hostDial(id)
	if err != nil {
		return errors.New("session isn't running")
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(20 * time.Second)) // a model switch waits for claude
	b, _ := json.Marshal(cmd)
	if _, err := c.Write(append(b, '\n')); err != nil {
		return err
	}
	for {
		line, err := r.ReadBytes('\n')
		if err != nil {
			return err
		}
		var m hostMsg
		if json.Unmarshal(line, &m) != nil || (!m.OK && m.Error == "") {
			continue
		}
		if m.Error != "" {
			return errors.New(m.Error)
		}
		scanCache.expire()
		return nil
	}
}

// hostAttach is the app's Jump in for a hosted session. It adds no window for a folder that
// has one: it goes to the nvim showing the chat, else opens the chat in an nvim there, else in
// a zoomed pane of the folder's window, else in a new window. A pane or window made here
// closes with the session.
func hostAttach(id, cwd string, v hostView, panes []pane, procs map[int]proc) string {
	q := func(s string) string { return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'" }
	for _, w := range v.Panes {
		if slices.ContainsFunc(panes, func(p pane) bool { return p.id == w }) {
			return "tmux attach -t " + q(w)
		}
	}
	window := `p=$(tmux new-window -P -F '#{pane_id}' -c ` + q(cwd) + `)`
	i := slices.IndexFunc(panes, func(p pane) bool { return p.path == cwd })
	if i >= 0 {
		window = `{ p=$(tmux split-window -P -F '#{pane_id}' -t ` + q(panes[i].id) + ` -c ` + q(cwd) + `) && tmux resize-pane -Z -t "$p" || ` + window + `; }`
	}
	fresh := window + ` && tmux send-keys -t "$p" ` + q("exec nvim '+Handy jump "+id+"'") + ` Enter && tmux attach -t "$p"`
	for _, p := range panes {
		if p.path != cwd {
			continue
		}
		if nvim, sock := nvimIn(p.pid, procs); sock != "" {
			return `if timeout 3 ` + q(nvim) + ` --server ` + q(sock) + ` --remote-expr ` + q("execute('Handy open "+id+"')") +
				` >/dev/null; then tmux attach -t ` + q(p.id) + `; else ` + fresh + `; fi`
		}
	}
	return fresh
}

// nvimIn is the nvim running under a pane's process: its binary and the socket it listens
// on ("" when there's none).
func nvimIn(panePid int, procs map[int]proc) (bin, sock string) {
	for pid, pr := range procs {
		if pr.comm != "nvim" {
			continue
		}
		for p, depth := pid, 0; p > 1 && depth < 32; p, depth = procs[p].ppid, depth+1 {
			if p != panePid {
				continue
			}
			// Only the process with the editor in it (not the terminal UI) has a socket
			for _, e := range strings.Split(readFile(fmt.Sprintf("/proc/%d/environ", pid)), "\x00") {
				if dir, ok := strings.CutPrefix(e, "XDG_RUNTIME_DIR="); ok {
					s := filepath.Join(dir, fmt.Sprintf("nvim.%d.0", pid))
					if _, err := os.Stat(s); err == nil {
						bin, _ = os.Readlink(fmt.Sprintf("/proc/%d/exe", pid))
						return bin, s
					}
				}
			}
			break
		}
	}
	return "", ""
}

// --- the host process: agentd host <id> <cwd> <new|resume> [model] ---

type host struct {
	id    string
	mu    sync.Mutex
	view  hostView
	live  string // the reply being written
	dirty bool   // live changed since watchers last heard

	pending  []permitReq // permission prompts, oldest first
	stdin    io.WriteCloser
	wmu      sync.Mutex
	calls    map[string]chan string // control request id -> its error ("" on success)
	next     int
	watchers map[*watcher]bool
	titled   bool // a title was made (or is being made) for the chat
}

type permitReq struct {
	id, tool, description string
	input, suggestions    json.RawMessage
}

type watcher struct {
	out  chan []byte
	done chan struct{}
	pane string
}

func runHost(args []string) {
	if len(args) < 3 {
		log.Fatal("usage: agentd host <id> <cwd> <new|resume> [model]")
	}
	id, cwd, resume := args[0], args[1], args[2] == "resume"
	model := ""
	if len(args) > 3 {
		model = args[3]
	}
	log.SetPrefix(short(id) + " ")
	sock := hostSocket(id)
	if c, err := net.Dial("unix", sock); err == nil {
		c.Close()
		log.Fatal("a host already runs this session")
	}
	os.Remove(sock)
	l, err := net.Listen("unix", sock)
	if err != nil {
		log.Fatal(err)
	}
	os.Chmod(sock, 0o600)

	h := &host{id: id, view: hostView{Status: "idle", Model: model}, calls: map[string]chan string{}, watchers: map[*watcher]bool{}}
	cmd := exec.Command(shell(), claudeArgs(id, resume, model)...)
	cmd.Dir = cwd
	cmd.Env = append(os.Environ(), "TERM=dumb")
	cmd.Stderr = os.Stderr
	h.stdin, _ = cmd.StdinPipe()
	stdout, _ := cmd.StdoutPipe()
	if err := cmd.Start(); err != nil {
		os.Remove(sock)
		log.Fatal(err)
	}
	log.Printf("claude %d in %s (%s)", cmd.Process.Pid, cwd, args[2])
	done := make(chan struct{})
	go func() {
		h.read(stdout)
		close(done)
	}()
	go h.flushLive(done)
	go func() {
		if err := h.control(map[string]any{"subtype": "initialize"}); err != nil {
			log.Printf("initialize: %v", err)
		}
	}()
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			go h.serve(c, cmd)
		}
	}()
	<-done
	err = cmd.Wait()
	l.Close()
	os.Remove(sock)
	log.Printf("claude exited: %v", err)
}

// read follows claude's output: turns starting and ending, the reply as it's written,
// permission prompts and the answers to agentd's control requests.
func (h *host) read(r io.Reader) {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 1<<20), 64<<20)
	for sc.Scan() {
		var ev struct {
			Type      string          `json:"type"`
			Subtype   string          `json:"subtype"`
			Model     string          `json:"model"`
			Parent    *string         `json:"parent_tool_use_id"`
			RequestID string          `json:"request_id"`
			Request   json.RawMessage `json:"request"`
			Response  struct {
				Subtype   string `json:"subtype"`
				RequestID string `json:"request_id"`
				Error     string `json:"error"`
			} `json:"response"`
			Event struct {
				Type  string `json:"type"`
				Delta struct {
					Type string `json:"type"`
					Text string `json:"text"`
				} `json:"delta"`
			} `json:"event"`
		}
		if json.Unmarshal(sc.Bytes(), &ev) != nil {
			continue // the shell's own output
		}
		top := ev.Parent == nil
		switch ev.Type {
		case "system":
			if ev.Subtype == "init" && ev.Model != "" {
				h.update(func(v *hostView) { v.Model = ev.Model })
			}
		case "stream_event":
			if !top {
				break
			}
			h.update(func(v *hostView) {
				if v.Status == "idle" {
					v.Status = "working" // a turn it started itself (a background task finished)
				}
			})
			switch {
			case ev.Event.Type == "message_start":
				h.setLive("")
			case ev.Event.Type == "content_block_delta" && ev.Event.Delta.Type == "text_delta":
				h.mu.Lock()
				h.live += ev.Event.Delta.Text
				h.dirty = true
				h.mu.Unlock()
			}
		case "assistant":
			if top {
				h.setLive("") // the transcript has it now
			}
		case "result":
			h.setLive("")
			h.mu.Lock()
			if !h.titled {
				h.titled = true
				go h.title()
			}
			h.mu.Unlock()
			h.update(func(v *hostView) {
				if v.Status == "working" {
					v.Status = "idle"
				}
			})
		case "control_request":
			h.request(ev.RequestID, ev.Request)
		case "control_response":
			h.mu.Lock()
			ch := h.calls[ev.Response.RequestID]
			delete(h.calls, ev.Response.RequestID)
			h.mu.Unlock()
			if ch != nil {
				ch <- ev.Response.Error
			}
		}
	}
}

// title names a new chat. Claude Code writes an ai-title only in interactive and SDK
// sessions: `claude -p` keeps one it finds but never makes one, so a hosted chat would be
// titled with whatever you said last. After the first turn, Haiku names it from your first
// message, once, in a line of the transcript like Claude Code's own (it keeps it from then
// on, and every client and `claude --resume` shows it).
func (h *host) title() {
	t := readTranscript(h.id)
	first := ""
	for _, m := range t.messages {
		if m.Role == "user" {
			first = m.Text
			break
		}
	}
	if t.title != "" || first == "" {
		return
	}
	if r := []rune(first); len(r) > 4000 {
		first = string(r[:4000])
	}
	var out []byte
	var err error
	title := ""
	for _, model := range quickModels() { // Haiku, else a cheap model, when Claude's limit is used up
		cmd := exec.Command(shell(), "-ic", `exec "$@"`, "zsh", claudeBin(), "-p", "--model", model,
			"--no-session-persistence", "--tools", "", "--settings", `{"disableAllHooks":true}`,
			"--system-prompt", "You name chats with a coding agent. Reply with a title of 3 to 6 words for the chat that begins with the user's message, and nothing else: no quotes, no full stop.")
		cmd.Dir, cmd.Stdin = home, strings.NewReader(first)
		out, err = cmd.Output()
		if title = strings.Trim(firstLine(string(out)), "\"'.` "); err == nil && title != "" {
			break
		}
	}
	if err != nil || title == "" || len([]rune(title)) > 80 {
		log.Printf("title: %v %q", err, out)
		h.mu.Lock()
		h.titled = false // the next turn tries again
		h.mu.Unlock()
		return
	}
	line, _ := json.Marshal(map[string]string{"type": "ai-title", "aiTitle": title, "sessionId": h.id})
	f, err := os.OpenFile(transcriptPath(h.id), os.O_WRONLY|os.O_APPEND, 0)
	if err != nil {
		log.Printf("title: %v", err)
		return
	}
	defer f.Close()
	f.Write(append(line, '\n')) // one write: whole even if claude appends at the same time
	log.Printf("titled %q", title)
}

// request handles claude asking agentd something: only permission prompts are expected.
func (h *host) request(id string, raw json.RawMessage) {
	var req struct {
		Subtype     string          `json:"subtype"`
		Tool        string          `json:"tool_name"`
		Description string          `json:"description"`
		Input       json.RawMessage `json:"input"`
		Suggestions json.RawMessage `json:"permission_suggestions"`
	}
	json.Unmarshal(raw, &req)
	if req.Subtype != "can_use_tool" {
		h.write(map[string]any{"type": "control_response", "response": map[string]any{
			"subtype": "error", "request_id": id, "error": "agentd doesn't handle " + req.Subtype}})
		return
	}
	h.mu.Lock()
	h.pending = append(h.pending, permitReq{id: id, tool: req.Tool, description: req.Description, input: req.Input, suggestions: req.Suggestions})
	h.mu.Unlock()
	h.showPermit()
	log.Printf("permission: %s", req.Tool)
}

// showPermit puts the oldest open permission prompt in the state, or clears it.
func (h *host) showPermit() {
	h.mu.Lock()
	var p *permitReq
	if len(h.pending) > 0 {
		first := h.pending[0]
		p = &first
	}
	h.mu.Unlock()
	h.update(func(v *hostView) {
		if p == nil {
			if v.Status == "waiting" {
				v.Status = "working"
			}
			v.Permit, v.Ask = nil, ""
			return
		}
		v.Status = "waiting"
		v.Ask = "Allow " + p.tool + "?"
		if p.description != "" {
			v.Ask = "Allow " + p.tool + ": " + p.description + "?"
		}
		v.Permit = []Choice{{ID: "allow", Name: "Allow"}}
		if len(p.suggestions) > 2 { // not null or []
			v.Permit = append(v.Permit, Choice{ID: "always", Name: "Always allow"})
		}
		v.Permit = append(v.Permit, Choice{ID: "deny", Name: "Reject"})
	})
}

// permit answers the oldest permission prompt.
func (h *host) permit(option string) error {
	h.mu.Lock()
	if len(h.pending) == 0 {
		h.mu.Unlock()
		return errors.New("nothing is waiting for permission")
	}
	p := h.pending[0]
	h.mu.Unlock()
	answer := map[string]any{"behavior": "allow", "updatedInput": p.input}
	switch option {
	case "allow":
	case "always":
		answer["updatedPermissions"] = p.suggestions
	case "deny":
		answer = map[string]any{"behavior": "deny", "message": "The user rejected this."}
	default:
		return errors.New("that isn't one of the choices")
	}
	h.mu.Lock()
	h.pending = h.pending[1:]
	h.mu.Unlock()
	h.write(map[string]any{"type": "control_response", "response": map[string]any{
		"subtype": "success", "request_id": p.id, "response": answer}})
	h.showPermit()
	return nil
}

// control sends claude a control request (interrupt, set_model...) and waits for its answer.
func (h *host) control(req map[string]any) error {
	h.mu.Lock()
	h.next++
	id := fmt.Sprintf("agentd_%d", h.next)
	ch := make(chan string, 1)
	h.calls[id] = ch
	h.mu.Unlock()
	if err := h.write(map[string]any{"type": "control_request", "request_id": id, "request": req}); err != nil {
		return err
	}
	select {
	case e := <-ch:
		if e != "" {
			return errors.New(e)
		}
		return nil
	case <-time.After(15 * time.Second):
		return errors.New("claude didn't answer")
	}
}

func (h *host) write(v any) error {
	b, _ := json.Marshal(v)
	h.wmu.Lock()
	defer h.wmu.Unlock()
	_, err := h.stdin.Write(append(b, '\n'))
	return err
}

// do runs one client command.
func (h *host) do(c hostCmd, cmd *exec.Cmd) error {
	switch {
	case c.Send != "":
		h.update(func(v *hostView) {
			if v.Status == "idle" {
				v.Status = "working"
			}
		})
		return h.write(map[string]any{"type": "user", "session_id": h.id, "parent_tool_use_id": nil,
			"message": map[string]any{"role": "user", "content": c.Send}})
	case c.Interrupt:
		return h.control(map[string]any{"subtype": "interrupt"})
	case c.Model != "":
		if err := h.control(map[string]any{"subtype": "set_model", "model": c.Model}); err != nil {
			return err
		}
		h.update(func(v *hostView) { v.Model = c.Model })
		return nil
	case c.Effort != "":
		// Claude Code's effort; the gateway turns it into other labs' reasoning effort
		if err := h.control(map[string]any{"subtype": "apply_flag_settings", "settings": map[string]any{"effortLevel": c.Effort}}); err != nil {
			return err
		}
		h.update(func(v *hostView) { v.Effort = c.Effort })
		return nil
	case c.Permit != "":
		return h.permit(c.Permit)
	case c.Close:
		h.stdin.Close() // claude finishes what it's doing and exits
		go func() {
			time.Sleep(10 * time.Second)
			cmd.Process.Signal(syscall.SIGTERM) // still busy (a background task): stop it
		}()
		return nil
	}
	return errors.New("unknown command")
}

// serve talks to one client: state first, then its commands; a watcher also gets every
// change of state and of the live text.
func (h *host) serve(c net.Conn, cmd *exec.Cmd) {
	defer c.Close()
	var wmu sync.Mutex // the answers and a watcher's stream share the connection
	put := func(m hostMsg) {
		b, _ := json.Marshal(m)
		wmu.Lock()
		c.Write(append(b, '\n'))
		wmu.Unlock()
	}
	h.mu.Lock()
	v := h.view
	h.mu.Unlock()
	put(hostMsg{State: &v})
	var w *watcher
	defer func() {
		if w != nil {
			h.mu.Lock()
			delete(h.watchers, w)
			h.mu.Unlock()
			close(w.done)
			h.update(func(*hostView) {}) // its pane leaves the state
		}
	}()
	sc := bufio.NewScanner(c)
	sc.Buffer(make([]byte, 1<<20), 8<<20)
	for sc.Scan() {
		var m hostCmd
		if json.Unmarshal(sc.Bytes(), &m) != nil {
			put(hostMsg{Error: "bad command"})
			continue
		}
		if m.Watch {
			if w == nil {
				w = &watcher{out: make(chan []byte, 256), done: make(chan struct{}), pane: m.Pane}
				go func(w *watcher) {
					for {
						select {
						case <-w.done:
							return
						case b := <-w.out:
							wmu.Lock()
							_, err := c.Write(b)
							wmu.Unlock()
							if err != nil {
								c.Close()
								return
							}
						}
					}
				}(w)
				h.mu.Lock()
				h.watchers[w] = true
				live := h.live
				h.mu.Unlock()
				h.update(func(*hostView) {}) // its pane joins the state
				h.send(w, hostMsg{Live: &live})
			}
			put(hostMsg{OK: true})
			continue
		}
		if err := h.do(m, cmd); err != nil {
			put(hostMsg{Error: err.Error()})
		} else {
			put(hostMsg{OK: true})
		}
	}
}

// update changes the state and tells the watchers, if it changed.
func (h *host) update(f func(*hostView)) {
	h.mu.Lock()
	before, _ := json.Marshal(h.view)
	f(&h.view)
	h.view.Panes = nil
	for w := range h.watchers {
		if w.pane != "" {
			h.view.Panes = append(h.view.Panes, w.pane)
		}
	}
	v := h.view
	ws := h.watcherList()
	h.mu.Unlock()
	if after, _ := json.Marshal(v); string(after) == string(before) {
		return
	}
	for _, w := range ws {
		h.send(w, hostMsg{State: &v})
	}
}

func (h *host) setLive(s string) {
	h.mu.Lock()
	changed := h.live != s
	h.live, h.dirty = s, h.dirty || changed
	h.mu.Unlock()
}

// flushLive sends the live text to the watchers at most every 80 ms.
func (h *host) flushLive(done chan struct{}) {
	t := time.NewTicker(80 * time.Millisecond)
	defer t.Stop()
	for {
		select {
		case <-done:
			return
		case <-t.C:
		}
		h.mu.Lock()
		if !h.dirty {
			h.mu.Unlock()
			continue
		}
		h.dirty = false
		live := h.live
		ws := h.watcherList()
		h.mu.Unlock()
		for _, w := range ws {
			h.send(w, hostMsg{Live: &live})
		}
	}
}

func (h *host) watcherList() []*watcher {
	ws := make([]*watcher, 0, len(h.watchers))
	for w := range h.watchers {
		ws = append(ws, w)
	}
	return ws
}

// send queues a line for a watcher; one too slow to keep up loses this line, not the host.
func (h *host) send(w *watcher, m hostMsg) {
	b, _ := json.Marshal(m)
	select {
	case w.out <- append(b, '\n'):
	default:
	}
}
