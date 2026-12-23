package main

import (
	"context"
	"fmt"
	"log"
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
	Effort   string   `json:"effort,omitempty"`  // hosted: the effort chosen for it (low ... max); "" for the default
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
	Started    int64    `json:"started"` // its first message, unix seconds: what the list is ordered by
	// Since: when what it's doing now began, unix seconds, for the app's elapsed times. Working
	// or at a permission prompt: the turn's start. Waiting on background tasks or on your
	// answer: its last message. 0 when idle.
	Since    int64  `json:"since,omitempty"`
	Frontend string `json:"frontend"` // handy (hosted, host.go) | terminal (claude in tmux) | background
	// Links: the PRs, issues, runs, Linear tickets and marshal integrations it's about, newest
	// mention first (see refs.go)
	Links []string `json:"links,omitempty"`
	// Unlinked: the links you removed from it (unlink.go), for the app to leave out too.
	Unlinked []string `json:"unlinked,omitempty"`
	// Blocked: its turn ended on a plan's limit and it waits for the reset (blocked.go)
	Blocked *Blocked `json:"blocked,omitempty"`

	blockedID string // the error message it's blocked on
	pane      string // its tmux pane id, if any
	pid       int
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
	Host     string        `json:"host"`
	Sessions []Agent       `json:"sessions"`
	Windows  []Window      `json:"windows"`
	Repos    []string      `json:"repos"`
	Ops      []Op          `json:"ops"`              // spawning and terminating machines (ops.go)
	Config   *ConfigStatus `json:"config,omitempty"` // the dotfiles against origin (config.go)
	Clones   []Clone       `json:"clones"`           // repos being cloned, or that failed to (github.go)
}

type daemon struct {
	name string

	mu    sync.Mutex
	queue map[string][]*reply // per session, in order; see queue.go
	// resumeModel: the model a closed session resumes on, chosen before your reply (POST /model)
	resumeModel map[string]string
	pumpMu      sync.Mutex
	push        pushState
	apns        *apnsClient
	quietSince  time.Time             // when everything last went idle and seen; zero while active
	hooks       map[string]*hookState // session id -> what its hooks said last
	status      map[string]string     // session id -> status at the last push tick
	lastMsg     map[string]string     // session id -> newest message at the last push tick
	unseen      map[string]string     // sessions finished that you haven't read yet: id -> name
	read        map[string]string     // session id -> the newest message you've read in the app
	blocked     map[string]string     // session id -> the error it's blocked on, at the last push tick
}

func newDaemon(name string) *daemon {
	d := &daemon{name: name, queue: map[string][]*reply{}, resumeModel: map[string]string{}, status: map[string]string{}, lastMsg: map[string]string{}, unseen: map[string]string{}, read: map[string]string{}, hooks: map[string]*hookState{}, blocked: map[string]string{}}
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

// listRepos returns the git checkouts in ~/code, one or two levels deep (~/code/cedana/cedana),
// and the ones dirs (running sessions' and tmux windows' directories) are in.
func listRepos(dirs []string) []string {
	return reposCache.get(30*time.Second, func() []string { return readRepos(dirs) })
}

func readRepos(dirs []string) []string {
	repos := []string{}
	for _, pattern := range []string{"*/.git", "*/*/.git"} {
		m, _ := filepath.Glob(filepath.Join(home, "code", pattern))
		for _, g := range m {
			repos = append(repos, filepath.Dir(g))
		}
	}
	for _, d := range dirs {
		if r := gitRoot(d); r != "" {
			repos = append(repos, r)
		}
	}
	sort.Strings(repos)
	return slices.Compact(repos)
}

// gitRoot is the directory at or above dir that has a .git, "" when there's none below home.
func gitRoot(dir string) string {
	for d := filepath.Clean(dir); d != home && strings.HasPrefix(d, home+"/"); d = filepath.Dir(d) {
		if _, err := os.Stat(filepath.Join(d, ".git")); err == nil {
			return d
		}
	}
	return ""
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
	sessions, windows := d.sessions(), listWindows()
	repos := listRepos(func() []string {
		dirs := []string{}
		for _, a := range sessions {
			dirs = append(dirs, a.Cwd)
		}
		for _, w := range windows {
			dirs = append(dirs, w.Path)
		}
		return dirs
	}())
	// A checkout still being cloned isn't a project yet
	repos = slices.DeleteFunc(slices.Clone(repos), func(r string) bool {
		return slices.ContainsFunc(clones, func(c Clone) bool { return c.Path == r })
	})
	return HostState{Host: d.name, Sessions: sessions, Windows: windows, Repos: repos, Ops: listOps(),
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

	// Candidates: claude processes started with a session id (hosts, an editor's agent), and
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

	agents := []Agent{}
	for id, pid := range pids {
		a := Agent{ID: id, Status: "idle", pid: pid, Frontend: "background"}
		a.Cwd, _ = os.Readlink(fmt.Sprintf("/proc/%d/cwd", pid))

		// Walk up to its tmux pane. Claude running under an editor isn't typed into: replies
		// wait until it exits, then resume it hosted.
		inEditor := false
		for p, depth := pid, 0; p > 1 && depth < 32; p, depth = procs[p].ppid, depth+1 {
			inEditor = inEditor || procs[p].comm == "nvim"
			if pn, ok := paneByPid[p]; ok {
				a.Target, a.pane = pn.target, pn.id
				a.Attach = "tmux attach -t " + pn.id
				break
			}
		}
		if a.pane != "" && !inEditor {
			a.Frontend = "terminal"
		}

		t := readTranscript(id)
		a.Title, a.Prompt, a.Activity, a.Done, a.Total, a.Todos = t.title, t.prompt, t.activity, t.done, t.total, t.todos
		a.Last, a.Updated, a.Model, a.ModelID = lastID(t.messages), t.mod.Unix(), t.model, t.modelID
		a.Background = t.runningBackground(time.Now())
		a.Started = time.Now().Unix() // no messages yet: it just started
		if len(t.messages) > 0 {
			a.Started = t.messages[0].At
		}
		if i := indexOf(t.messages, a.Last); i >= 0 {
			a.lastRole = t.messages[i].Role
		}
		if a.Cwd == "" {
			a.Cwd = t.cwd
		}
		view, hosted := hostedView(id)
		if hosted {
			a.Frontend, a.Attach = "handy", hostAttach(id, a.Cwd, view, panes, procs)
			if view.Model != "" {
				a.ModelID = view.Model
			}
			a.Effort = view.Effort
		}
		a.Unlinked = removedLinks(id)
		a.Links = without(sessionLinks(id, a.Cwd, t.title, t.refs), a.Unlinked)

		h, hooked := hooks[id]
		if hosted {
			a.Status, a.Permit = view.Status, view.Permit
			if view.Ask != "" {
				a.Activity = view.Ask
			}
		} else if hooked {
			a.Status = h.status
			if h.status == "working" && !t.midTurn && t.mod.After(h.at) {
				a.Status = "idle" // interrupted: no Stop hook comes, but the transcript shows it
			}
		} else if t.midTurn && time.Since(t.mod) < 10*time.Minute {
			a.Status = "working" // nothing else to ask: trust the transcript
		}
		if hooked && h.activity != "" && a.Status != "idle" && !(hosted && a.Status == "waiting") {
			a.Activity = h.activity
		}
		if a.Status == "idle" {
			if a.Blocked = blockedFor(id, a.ModelID, t, time.Now()); a.Blocked != nil {
				a.blockedID = t.apiErr.id
			}
			a.Activity = ""
			// Ended on a question for you (the chat's tap-to-answer choices): it needs you
			// until you reply. Recent turns only, so a restart doesn't ask the model about old ones.
			// Not while its background tasks run: they wake it with a turn of its own, so you're
			// only what it waits on once they're done (the chat still offers the choices).
			if i := indexOf(t.messages, a.Last); i >= 0 && a.lastRole == "assistant" && !t.midTurn && len(a.Background) == 0 &&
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
		agents = append(agents, a)
	}
	// Newest started first: a fixed order, so sessions don't move as they work
	sort.Slice(agents, func(i, j int) bool {
		return agents[i].Started > agents[j].Started || agents[i].Started == agents[j].Started && agents[i].ID < agents[j].ID
	})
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

// handleNew starts a hosted session (host.go) in a directory {"Repo", "Prompt", "Model"},
// and returns its id once the prompt is in. The app sends a checkout under ~/code;
// handy.nvim sends wherever you're editing (a worktree in /tmp, say).
func (d *daemon) handleNew(w http.ResponseWriter, r *http.Request) {
	body, ok := decode(r)
	dir, prompt := filepath.Clean(body["Repo"]), strings.TrimSpace(body["Prompt"])
	if !ok || prompt == "" || !filepath.IsAbs(dir) {
		http.Error(w, "need Repo and Prompt", http.StatusBadRequest)
		return
	}
	if st, err := os.Stat(dir); err != nil || !st.IsDir() ||
		!(strings.HasPrefix(dir, home+"/") || strings.HasPrefix(dir, "/tmp/")) {
		http.Error(w, "no such directory "+dir, http.StatusBadRequest)
		return
	}
	id := newSessionID()
	if err := startHost(id, dir, false, strings.TrimSpace(body["Model"])); err != nil {
		http.Error(w, err.Error(), http.StatusGatewayTimeout)
		return
	}
	if err := hostDo(id, hostCmd{Send: prompt}); err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
		return
	}
	log.Printf("new %s in %s", short(id), dir)
	writeJSON(w, map[string]string{"id": id})
}

// asksNow is asksFor without waiting: the choices if they're known, otherwise none yet while
// the model is asked in the background (a later look has them).
func asksNow(id, text string) []Question {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	return asksFor(ctx, id, text)
}
