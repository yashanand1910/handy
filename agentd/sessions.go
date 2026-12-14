package main

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Agent is one Claude session, as the app's Agent struct decodes it.
type Agent struct {
	ID       string   `json:"id"`
	Cwd      string   `json:"cwd"`
	Target   string   `json:"target,omitempty"` // tmux session:window.pane
	Title    string   `json:"title,omitempty"`
	Attach   string   `json:"attach,omitempty"` // command Rootshell runs to land in the pane
	Status   string   `json:"status"`           // working | waiting | idle
	Prompt   string   `json:"prompt,omitempty"`
	Activity string   `json:"activity,omitempty"`
	Done     int      `json:"done"`
	Total    int      `json:"total"`
	Model    string   `json:"model,omitempty"`   // of the latest reply, e.g. "Fable 5.2"
	ModelID  string   `json:"modelId,omitempty"` // the model it's on: the latest reply's, or the one just chosen
	Permit   []Choice `json:"permit,omitempty"`  // answers to the open permission prompt
	Queued   []string `json:"queued,omitempty"`  // replies held until the turn ends
	Failed   []string `json:"failed,omitempty"`  // replies that never arrived; retry or delete
	Todos    []Todo   `json:"todos,omitempty"`
	Last     string   `json:"last,omitempty"` // newest user or assistant message, for unread
	Asks     string   `json:"asks,omitempty"` // the turn ended on a question for you: it, in a few words
	// Background: what it left running in the background and waits on (commands, monitors,
	// agents), oldest first. Its status stays idle: you can still reply.
	Background []string `json:"background,omitempty"`
	Updated    int64    `json:"updated"` // transcript's last change, unix seconds
	// Since: when what it's doing now began, unix seconds, for the app's elapsed times. Working
	// or at a permission prompt: the turn's start. Waiting on background tasks or on your
	// answer: its last message. 0 when idle.
	Since    int64  `json:"since,omitempty"`
	Frontend string `json:"frontend"` // nvim (avante) | terminal | background
	// Links: the PRs, issues, runs, Linear tickets and marshal integrations it's about, newest
	// mention first (see refs.go)
	Links []string `json:"links,omitempty"`

	socket string // the owning nvim's RPC socket, if any
	pane   string // its tmux pane id, if any
	pid    int
	// lastRole is who wrote the newest message (user or assistant)
	lastRole string // the claude process
}

// name is how the app labels the session.
func (a Agent) name() string {
	for _, s := range []string{a.Title, a.Prompt, filepath.Base(a.Cwd)} {
		if s != "" {
			return s
		}
	}
	return a.ID
}

type Window struct {
	Target  string `json:"target"`
	Session string `json:"session"`
	Name    string `json:"name"`
	Path    string `json:"path"`
	Command string `json:"command"`
}

type HostState struct {
	Host     string       `json:"host"`
	Sessions []Agent      `json:"sessions"`
	Windows  []Window     `json:"windows"`
	Repos    []string     `json:"repos"`
	Ops      []Op         `json:"ops"`    // spawning and terminating machines (ops.go)
	Config   ConfigStatus `json:"config"` // the dotfiles against origin (config.go)
	Clones   []Clone      `json:"clones"` // repos being cloned, or that failed to (github.go)
}

type daemon struct {
	name string

	mu         sync.Mutex
	queue      map[string][]*reply // per session, in order; see queue.go
	pumpMu     sync.Mutex
	push       pushState
	apns       *apnsClient
	quietSince time.Time             // when everything last went idle and seen; zero while active
	hooks      map[string]*hookState // session id -> what its hooks said last
	status     map[string]string     // session id -> status at the last push tick
	lastMsg    map[string]string     // session id -> newest message at the last push tick
	unseen     map[string]string     // sessions finished that you haven't read yet: id -> name
	read       map[string]string     // session id -> the newest message you've read in the app
}

func newDaemon(name string) *daemon {
	d := &daemon{name: name, queue: map[string][]*reply{}, status: map[string]string{}, lastMsg: map[string]string{}, unseen: map[string]string{}, read: map[string]string{}, hooks: map[string]*hookState{}}
	d.loadPush()
	d.loadQueue()
	d.apns = loadAPNs()
	return d
}

// proc is a /proc entry: enough to walk from a claude process up to its nvim and tmux pane.
type proc struct {
	pid, ppid int
	comm      string
	args      []string
}

func readProcs() map[int]proc {
	procs := map[int]proc{}
	entries, _ := os.ReadDir("/proc")
	for _, e := range entries {
		pid, err := strconv.Atoi(e.Name())
		if err != nil {
			continue
		}
		stat := readFile(fmt.Sprintf("/proc/%d/stat", pid))
		// pid (comm) state ppid ...; comm may contain spaces and parens
		i := strings.LastIndexByte(stat, ')')
		j := strings.IndexByte(stat, '(')
		if i < 0 || j < 0 {
			continue
		}
		f := strings.Fields(stat[i+1:])
		if len(f) < 2 {
			continue
		}
		ppid, _ := strconv.Atoi(f[1])
		args := strings.Split(strings.TrimRight(readFile(fmt.Sprintf("/proc/%d/cmdline", pid)), "\x00"), "\x00")
		procs[pid] = proc{pid: pid, ppid: ppid, comm: stat[j+1 : i], args: args}
	}
	return procs
}

// sessionID reads the session a claude process writes to: a new chat passes --session-id,
// a resumed one --resume (which keeps appending to the same transcript).
func sessionID(args []string) string {
	for i, a := range args {
		for _, flag := range []string{"--session-id", "--resume"} {
			if v, ok := strings.CutPrefix(a, flag+"="); ok {
				return v
			}
			if a == flag && i+1 < len(args) {
				return args[i+1]
			}
		}
	}
	return ""
}

// nvimSocket finds the RPC socket nvim (the --embed server) listens on by default.
func nvimSocket(pid int) string {
	dirs := []string{os.Getenv("XDG_RUNTIME_DIR"), fmt.Sprintf("/run/user/%d", os.Getuid())}
	for _, d := range dirs {
		if d == "" {
			continue
		}
		if m, _ := filepath.Glob(filepath.Join(d, fmt.Sprintf("nvim.%d.*", pid))); len(m) > 0 {
			return m[0]
		}
	}
	if m, _ := filepath.Glob(filepath.Join(os.TempDir(), "nvim.*", "*", fmt.Sprintf("nvim.%d.*", pid))); len(m) > 0 {
		return m[0]
	}
	return ""
}

type pane struct {
	session, target, id, path, command string
	pid                                int
}

func tmux(args ...string) (string, error) {
	out, err := exec.Command("tmux", args...).Output()
	return strings.TrimRight(string(out), "\n"), err
}

func listPanes() []pane {
	out, _ := tmux("list-panes", "-a", "-F",
		"#{session_name}\t#{session_name}:#{window_index}.#{pane_index}\t#{pane_id}\t#{pane_pid}\t#{pane_current_path}\t#{pane_current_command}")
	var panes []pane
	for _, line := range strings.Split(out, "\n") {
		f := strings.Split(line, "\t")
		if len(f) != 6 {
			continue
		}
		pid, _ := strconv.Atoi(f[3])
		panes = append(panes, pane{session: f[0], target: f[1], id: f[2], pid: pid, path: f[4], command: f[5]})
	}
	return panes
}

func listWindows() []Window { return windowsCache.get(time.Second, readWindows) }

func readWindows() []Window {
	out, _ := tmux("list-windows", "-a", "-F",
		"#{session_name}:#{window_index}\t#{session_name}\t#{window_name}\t#{pane_current_path}\t#{pane_current_command}")
	windows := []Window{}
	for _, line := range strings.Split(out, "\n") {
		if f := strings.Split(line, "\t"); len(f) == 5 {
			windows = append(windows, Window{Target: f[0], Session: f[1], Name: f[2], Path: f[3], Command: f[4]})
		}
	}
	return windows
}

// listRepos returns the git checkouts in ~/code, one or two levels deep (~/code/cedana/cedana).
func listRepos() []string { return reposCache.get(30*time.Second, readRepos) }

func readRepos() []string {
	repos := []string{}
	for _, pattern := range []string{"*/.git", "*/*/.git"} {
		m, _ := filepath.Glob(filepath.Join(home, "code", pattern))
		for _, g := range m {
			repos = append(repos, filepath.Dir(g))
		}
	}
	sort.Strings(repos)
	return repos
}

// ttl caches an expensive read for a short while, so several event streams, the push loop
// and the queue share one scan of /proc, tmux and nvim instead of each doing their own.
type ttl[T any] struct {
	mu  sync.Mutex
	at  time.Time
	val T
}

func (c *ttl[T]) get(maxAge time.Duration, read func() T) T {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.at.IsZero() || time.Since(c.at) > maxAge {
		c.val, c.at = read(), time.Now()
	}
	return c.val
}

func (c *ttl[T]) expire() {
	c.mu.Lock()
	c.at = time.Time{}
	c.mu.Unlock()
}

var (
	scanCache    ttl[[]Agent]
	windowsCache ttl[[]Window]
	reposCache   ttl[[]string]
)

// sessions lists the running Claude sessions, newest transcript first, with their queues.
func (d *daemon) sessions() []Agent {
	scanned := scanCache.get(500*time.Millisecond, d.scan)
	agents := make([]Agent, len(scanned)) // a copy: the queue fields below are per call
	copy(agents, scanned)
	d.mu.Lock()
	for i := range agents {
		for _, q := range d.queue[agents[i].ID] {
			switch {
			case q.Failed:
				agents[i].Failed = append(agents[i].Failed, q.Text)
			case q.Sent.IsZero():
				agents[i].Queued = append(agents[i].Queued, q.Text)
			}
		}
	}
	d.mu.Unlock()
	return agents
}

// state is everything the app shows for this machine.
func (d *daemon) state() HostState {
	clones := listClones()
	// A checkout still being cloned isn't a project yet
	repos := slices.DeleteFunc(slices.Clone(listRepos()), func(r string) bool {
		return slices.ContainsFunc(clones, func(c Clone) bool { return c.Path == r })
	})
	return HostState{Host: d.name, Sessions: d.sessions(), Windows: listWindows(), Repos: repos, Ops: listOps(),
		Config: configState(), Clones: clones}
}

// scan finds the running Claude sessions: the expensive part of sessions().
func (d *daemon) scan() []Agent {
	procs := readProcs()
	panes := listPanes()
	paneByPid := map[int]pane{}
	for _, p := range panes {
		paneByPid[p.pid] = p
	}

	// Candidates: claude processes started with a session id (avante, headless resumes), and
	// any session the hooks have seen with its process still alive (e.g. claude in a terminal).
	pids := map[string]int{}
	for _, p := range procs {
		if id := sessionID(p.args); id != "" && len(p.args) > 0 && strings.Contains(filepath.Base(p.args[0]), "claude") {
			if _, dup := pids[id]; !dup {
				pids[id] = p.pid
			}
		}
	}
	hooks := d.hookSessions()
	for id, h := range hooks {
		if _, ok := pids[id]; !ok && h.pid > 0 {
			pids[id] = h.pid
		}
	}

	avante := map[string]map[string]avanteChat{} // socket -> session id -> chat
	type ranked struct {
		Agent
		mod time.Time
	}
	var list []ranked
	for id, pid := range pids {
		a := Agent{ID: id, Status: "idle", pid: pid, Frontend: "background"}
		a.Cwd, _ = os.Readlink(fmt.Sprintf("/proc/%d/cwd", pid))

		// Walk up: the first nvim with a socket owns the chat, the first pane pid is its tmux pane.
		for p, depth := pid, 0; p > 1 && depth < 32; p, depth = procs[p].ppid, depth+1 {
			if a.socket == "" && procs[p].comm == "nvim" {
				a.socket = nvimSocket(p)
			}
			if pn, ok := paneByPid[p]; ok {
				a.Target, a.pane = pn.target, pn.id
				a.Attach = "tmux attach -t " + pn.id
				break
			}
		}
		switch {
		case a.socket != "":
			a.Frontend = "nvim"
		case a.pane != "":
			a.Frontend = "terminal"
		}

		t := readTranscript(id)
		a.Title, a.Prompt, a.Activity, a.Done, a.Total, a.Todos = t.title, t.prompt, t.activity, t.done, t.total, t.todos
		a.Last, a.Updated, a.Model, a.ModelID = lastID(t.messages), t.mod.Unix(), t.model, t.modelID
		if p, ok := pickedModel(id, t.modelID); ok {
			a.ModelID = p
		}
		a.Background = t.runningBackground(time.Now())
		if i := indexOf(t.messages, a.Last); i >= 0 {
			a.lastRole = t.messages[i].Role
		}
		if a.Cwd == "" {
			a.Cwd = t.cwd
		}
		a.Links = sessionLinks(id, a.Cwd, t.title, t.refs)

		chats, ok := avante[a.socket]
		if !ok && a.socket != "" {
			chats = avanteChats(a.socket)
			avante[a.socket] = chats
		}
		h, hooked := hooks[id]
		if c, ok := chats[id]; ok {
			switch {
			case c.Waiting:
				a.Status, a.Permit = "waiting", c.Options
			case c.Generating:
				a.Status = "working"
			}
		} else if hooked {
			a.Status = h.status
			if h.status == "working" && !t.midTurn && t.mod.After(h.at) {
				a.Status = "idle" // interrupted: no Stop hook comes, but the transcript shows it
			}
		} else if t.midTurn && time.Since(t.mod) < 10*time.Minute {
			a.Status = "working" // nothing else to ask: trust the transcript
		}
		if hooked && h.activity != "" && a.Status != "idle" {
			a.Activity = h.activity
		}
		if a.Status == "idle" {
			a.Activity = ""
			// Ended on a question for you (the chat's tap-to-answer choices): it needs you
			// until you reply. Recent turns only, so a restart doesn't ask the model about old ones.
			if i := indexOf(t.messages, a.Last); i >= 0 && a.lastRole == "assistant" && !t.midTurn &&
				time.Since(t.mod) < 24*time.Hour && mayAsk(t.messages[i].Text) {
				a.Asks = needsYou(asksNow(a.Last, t.messages[i].Text))
			}
		}
		switch i := indexOf(t.messages, a.Last); {
		case a.Status != "idle":
			if !t.turnStart.IsZero() {
				a.Since = t.turnStart.Unix()
			}
		case (a.Asks != "" || len(a.Background) > 0) && i >= 0:
			a.Since = t.messages[i].At
		}
		list = append(list, ranked{a, t.mod})
	}
	sort.Slice(list, func(i, j int) bool { return list[i].mod.After(list[j].mod) })
	agents := make([]Agent, len(list))
	for i, r := range list {
		agents[i] = r.Agent
	}
	return agents
}

// lastID is the newest user or assistant message, for unread.
func lastID(msgs []Message) string {
	for i := len(msgs) - 1; i >= 0; i-- {
		if msgs[i].Role != "tool" {
			return msgs[i].ID
		}
	}
	return ""
}

func (d *daemon) find(id string) (Agent, bool) {
	for _, a := range d.sessions() {
		if a.ID == id {
			return a, true
		}
	}
	return Agent{}, false
}

func (d *daemon) handleState(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, d.state())
}

func (d *daemon) handleMessages(w http.ResponseWriter, r *http.Request) {
	msgs := readTranscript(r.PathValue("id")).messages
	if before := r.URL.Query().Get("before"); before != "" {
		msgs = msgs[:max(0, indexOf(msgs, before))] // unknown id: nothing older
	}
	writeJSON(w, tail(msgs, pageSize))
}

// pageSize is how many messages a chat opens with, and how many more each scroll up loads.
const pageSize = 80

func tail(msgs []Message, n int) []Message {
	if len(msgs) > n {
		msgs = msgs[len(msgs)-n:]
	}
	if msgs == nil {
		msgs = []Message{}
	}
	return msgs
}

func indexOf(msgs []Message, id string) int {
	for i := len(msgs) - 1; i >= 0; i-- {
		if msgs[i].ID == id {
			return i
		}
	}
	return -1
}

// handleNew starts a chat in a fresh nvim in the repo (see startNvim). It returns once the
// prompt is submitted, with the new session's id ("" if it took too long to get one).
func (d *daemon) handleNew(w http.ResponseWriter, r *http.Request) {
	body, ok := decode(r)
	repo, prompt := filepath.Clean(body["Repo"]), strings.TrimSpace(body["Prompt"])
	if !ok || prompt == "" || !strings.HasPrefix(repo, filepath.Join(home, "code")+"/") {
		http.Error(w, "need Repo (under ~/code) and Prompt", http.StatusBadRequest)
		return
	}
	// Only the checkouts the app is shown, not any directory
	if !slices.Contains(listRepos(), repo) {
		http.Error(w, "no such repo "+repo, http.StatusBadRequest)
		return
	}
	socket, err := startNvim(repo)
	if err != nil {
		http.Error(w, err.Error(), http.StatusGatewayTimeout)
		return
	}
	// A chosen model: connect, switch the model, then prompt
	if model := strings.TrimSpace(body["Model"]); model != "" && model != "default" {
		id, err := startWithModel(socket, model, prompt)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		writeJSON(w, map[string]string{"id": id})
		return
	}
	if err := avanteNew(socket, prompt); err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
		return
	}
	// The nvim is fresh, so its only chat is the new one; it gets an id once Claude starts.
	id := ""
	for deadline := time.Now().Add(20 * time.Second); id == "" && time.Now().Before(deadline); time.Sleep(500 * time.Millisecond) {
		for k := range avanteChats(socket) {
			id = k
		}
	}
	writeJSON(w, map[string]string{"id": id})
}

// startNvim opens nvim in dir for a session of its own, and returns its socket once avante
// is loaded. It never reuses a running nvim or session: it takes an idle zsh in dir, else
// opens a pane for one (see freePane). nvim runs inside that zsh, so quitting it leaves a
// free shell for the next session.
func startNvim(dir string) (string, error) {
	id, pid, err := freePane(dir)
	if err != nil {
		return "", err
	}
	// Clear anything half-typed at the prompt, then start nvim
	if out, err := exec.Command("tmux", "send-keys", "-t", id, "C-u", "nvim", "Enter").CombinedOutput(); err != nil {
		return "", fmt.Errorf("tmux send-keys: %v %s", err, out)
	}
	for deadline := time.Now().Add(50 * time.Second); time.Now().Before(deadline); time.Sleep(500 * time.Millisecond) {
		if socket := descendantSocket(pid); socket != "" && avanteReady(socket) {
			return socket, nil
		}
	}
	return "", errors.New("nvim or avante didn't start in time")
}

// freePane returns a tmux pane (id and shell pid) with zsh idle at its prompt in dir: an
// existing one, else a new pane in dir's window, else a new window in the busiest session.
func freePane(dir string) (string, int, error) {
	panes := listPanes()
	for _, p := range panes {
		if p.path == dir && p.command == "zsh" {
			return p.id, p.pid, nil
		}
	}
	args := []string{"new-window"}
	for _, wdw := range listWindows() {
		if wdw.Path == dir {
			args = []string{"split-window", "-h", "-t", wdw.Target}
			break
		}
	}
	if len(panes) == 0 {
		args = []string{"new-session", "-d", "-s", filepath.Base(dir)}
	} else if args[0] == "new-window" {
		session, _ := tmux("list-sessions", "-F", "#{session_activity}\t#{session_name}")
		lines := strings.Split(session, "\n")
		sort.Strings(lines)
		args = append(args, "-t", strings.SplitN(lines[len(lines)-1], "\t", 2)[1]+":")
	}
	out, err := tmux(append(args, "-P", "-F", "#{pane_id}\t#{pane_pid}", "-c", dir, "zsh")...)
	f := strings.Split(out, "\t")
	if err != nil || len(f) != 2 {
		return "", 0, fmt.Errorf("tmux %s: %v", args[0], err)
	}
	pid, err := strconv.Atoi(f[1])
	return f[0], pid, err
}

// descendantSocket finds the RPC socket of the nvim running under a pane's pid.
func descendantSocket(root int) string {
	procs := readProcs()
	for _, p := range procs {
		if p.comm != "nvim" {
			continue
		}
		for pid, depth := p.pid, 0; pid > 1 && depth < 8; pid, depth = procs[pid].ppid, depth+1 {
			if pid == root {
				if s := nvimSocket(p.pid); s != "" {
					return s
				}
				break
			}
		}
	}
	return ""
}

// asksNow is asksFor without waiting: the choices if they're known, otherwise none yet while
// the model is asked in the background (a later look has them).
func asksNow(id, text string) []Question {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	return asksFor(ctx, id, text)
}
