package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Machine is one agentd the app can reach: every Cloudflare tunnel named handy-<name>.
type Machine struct {
	Name   string `json:"name"`
	URL    string `json:"url"`
	Online bool   `json:"online"`
}

var machines struct {
	sync.Mutex
	list []Machine
	at   time.Time
}

// handleMachines lists every machine, so the app finds new ones without setup. The tunnels
// come from Cloudflare (cert.pem, shared via the private image); online = has connections.
// ?fresh skips the 30 s cache: the app asks that way when a spawn or termination finishes.
func (d *daemon) handleMachines(w http.ResponseWriter, r *http.Request) {
	machines.Lock()
	defer machines.Unlock()
	if settings.Domain == "" { // just this machine, reached however the app reached it
		writeJSON(w, []Machine{{d.name, "", true}})
		return
	}
	if r.URL.Query().Has("fresh") || time.Since(machines.at) > 30*time.Second {
		if err := readMachines(); err != nil {
			http.Error(w, "cloudflared tunnel list failed", http.StatusBadGateway)
			return
		}
	}
	writeJSON(w, machines.list)
}

// listMachines is the machines, cached for 30 s; nil when they can't be read.
func listMachines() []Machine {
	machines.Lock()
	defer machines.Unlock()
	if time.Since(machines.at) > 30*time.Second && readMachines() != nil {
		return nil
	}
	return machines.list
}

// readMachines lists the tunnels into machines (locked).
func readMachines() error {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, "cloudflared", "tunnel", "list", "--output", "json").Output()
	var tunnels []struct {
		Name        string `json:"name"`
		Connections []any  `json:"connections"`
	}
	if err == nil {
		err = json.Unmarshal(out, &tunnels)
	}
	if err != nil {
		return err
	}
	machines.list = []Machine{}
	for _, t := range tunnels {
		if name, ok := strings.CutPrefix(t.Name, "handy-"); ok {
			machines.list = append(machines.list, Machine{name, machineURL(name), len(t.Connections) > 0})
		}
	}
	machines.at = time.Now()
	return nil
}

// stateSnap is the state as every event stream sends it, and its change key: a working
// session's transcript time ticks every second; alone, that isn't news (the app shows its
// activity, not its time). Everything else is.
type stateSnap struct{ json, key []byte }

var stateCache ttl[stateSnap]

func (d *daemon) stateSnap() stateSnap {
	st := d.state()
	key := st
	key.Sessions = make([]Agent, len(st.Sessions))
	for i, a := range st.Sessions {
		if a.Status != "idle" {
			a.Updated = 0
		}
		key.Sessions[i] = a
	}
	b, _ := json.Marshal(st)
	k, _ := json.Marshal(key)
	return stateSnap{b, k}
}

// handleEvents streams server-sent events: "state" whenever this machine's state changes
// and "load" when its CPU, GPU, memory or disk use has moved a few points. With ?session=<id>
// it streams only that chat's "messages" and "live" text instead.
// "drafts" (all of them, drafts.go) goes with the state, on connect and when one changes. Messages go as
// {reset, messages}: only the ones after the last sent (or after ?after=<id>, what the app
// already has); reset with the newest page when that id is unknown. A comment every 15s
// keeps proxies from closing the idle stream.
func (d *daemon) handleEvents(w http.ResponseWriter, r *http.Request) {
	flusher, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "streaming unsupported", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("X-Accel-Buffering", "no")
	session, after := r.URL.Query().Get("session"), r.URL.Query().Get("after")

	var lastKey []byte
	var lastLoad *Load
	draftsSent := -1
	opened := false // the session's first page has gone out
	// A hosted session's reply as it's written (host.go): its own event, as soon as it moves
	var live <-chan string
	if session != "" {
		ctx := r.Context()
		live = watchLive(ctx, session, r.URL.Query().Get("pane"))
	}
	beat := time.Now()
	tick := time.NewTicker(700 * time.Millisecond)
	defer tick.Stop()
	for {
		sent := false
		if session == "" {
			if st := stateCache.get(600*time.Millisecond, d.stateSnap); !bytes.Equal(st.key, lastKey) {
				fmt.Fprintf(w, "event: state\ndata: %s\n\n", st.json)
				lastKey, sent = st.key, true
			}
			if b, v := draftsSince(draftsSent); b != nil {
				fmt.Fprintf(w, "event: drafts\ndata: %s\n\n", b)
				draftsSent, sent = v, true
			}
			// The machine's load, for the app's usage bars, when it has moved (Load.moved)
			if l := currentLoad(); lastLoad == nil || l.moved(*lastLoad) {
				b, _ := json.Marshal(l)
				fmt.Fprintf(w, "event: load\ndata: %s\n\n", b)
				lastLoad, sent = &l, true
			}
		} else {
			msgs := readTranscript(session).messages
			reset, i := false, indexOf(msgs, after)
			if i < 0 {
				reset, msgs = true, tail(msgs, pageSize)
			} else {
				msgs = msgs[i+1:]
			}
			// An empty chat resets once, not on every tick
			if len(msgs) > 0 || (reset && !opened) {
				opened = true
				b, _ := json.Marshal(map[string]any{"reset": reset, "messages": tail(msgs, len(msgs))})
				fmt.Fprintf(w, "event: messages\ndata: %s\n\n", b)
				sent = true
				if len(msgs) > 0 {
					after = msgs[len(msgs)-1].ID
				}
			}
		}
		if !sent && time.Since(beat) > 15*time.Second {
			fmt.Fprint(w, ": beat\n\n")
			sent = true
		}
		if sent {
			beat = time.Now()
			flusher.Flush()
		}
		select {
		case <-r.Context().Done():
			return
		case <-tick.C:
		case text := <-live:
			b, _ := json.Marshal(map[string]string{"text": text})
			fmt.Fprintf(w, "event: live\ndata: %s\n\n", b)
			beat = time.Now()
			flusher.Flush()
		}
	}
}

// watchLive follows a hosted session's live text until ctx ends, sending only the newest
// (a slow reader skips steps, not the end). It (re)connects while the session isn't hosted,
// so a chat opened before a resume still gets it. pane: the tmux pane of the nvim showing it
// (handy.nvim on this machine), where the app's Jump in lands.
func watchLive(ctx context.Context, id, pane string) <-chan string {
	ch := make(chan string, 1)
	put := func(s string) {
		select {
		case <-ch:
		default:
		}
		ch <- s
	}
	go func() {
		for ctx.Err() == nil {
			c, r, _, err := hostDial(id)
			if err != nil {
				select {
				case <-ctx.Done():
				case <-time.After(2 * time.Second):
				}
				continue
			}
			stop := context.AfterFunc(ctx, func() { c.Close() })
			b, _ := json.Marshal(hostCmd{Watch: true, Pane: pane})
			c.Write(append(b, '\n'))
			for {
				line, err := r.ReadBytes('\n')
				if err != nil {
					break
				}
				var m hostMsg
				if json.Unmarshal(line, &m) == nil && m.Live != nil {
					put(*m.Live)
				}
			}
			stop()
			c.Close()
			put("") // the host went away mid-reply: nothing is being written now
		}
	}()
	return ch
}

// apiHTTP is for small API calls: they give up rather than hang a request.
var apiHTTP = &http.Client{Timeout: 20 * time.Second}

// Release is a published Handy build, from the handy repo's GitHub releases.
type Release struct {
	Tag   string `json:"tag"`
	Build int    `json:"build"` // v1.0.<build>
	Name  string `json:"name"`
	Notes string `json:"notes"`
	Date  string `json:"date"`
}

var releases struct {
	sync.Mutex
	list []Release
	at   time.Time
}

// handleReleases lists Handy's releases, newest first, for the app's update banner and
// release notes. CI publishes one once TestFlight has the build (a public repo: no login).
func (d *daemon) handleReleases(w http.ResponseWriter, r *http.Request) {
	releases.Lock()
	defer releases.Unlock()
	if time.Since(releases.at) > 5*time.Minute {
		ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		out, err := fetchURL(ctx, "https://api.github.com/repos/yashanand1910/handy/releases?per_page=50",
			map[string]string{"Accept": "application/vnd.github+json"})
		cancel()
		var raw []struct {
			Tag   string `json:"tag_name"`
			Name  string `json:"name"`
			Body  string `json:"body"`
			Date  string `json:"published_at"`
			Draft bool   `json:"draft"`
		}
		if err != nil || json.Unmarshal(out, &raw) != nil {
			http.Error(w, "couldn't read releases", http.StatusBadGateway)
			return
		}
		releases.list = []Release{}
		for _, x := range raw {
			build, err := strconv.Atoi(strings.TrimPrefix(x.Tag, "v1.0."))
			if x.Draft || err != nil {
				continue
			}
			releases.list = append(releases.list, Release{x.Tag, build, x.Name, x.Body, x.Date})
		}
		releases.at = time.Now()
	}
	writeJSON(w, releases.list)
}
