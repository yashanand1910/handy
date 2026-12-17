package main

import (
	"encoding/json"
	"log"
	"maps"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Every reply goes through the queue, and leaves it only once the transcript shows it
// arrived. A session that's mid-turn holds it; an idle one gets it now; a closed one is
// resumed with it. A delivery that doesn't show up in the transcript is retried, and the
// queue is saved, so a restart of agentd loses nothing.

type reply struct {
	Text   string    `json:"text"`
	Thread string    `json:"thread,omitempty"` // the thread it's in: Claude gets it in its tag
	Base   int       `json:"base"`             // matching messages before delivery; one more means it landed
	Sent   time.Time `json:"sent"`             // last delivery attempt
	Tries  int       `json:"tries"`            // delivery attempts
	// Failed: it never showed up after maxRetries deliveries. It stays (and holds the
	// replies behind it, to keep their order) until you retry or delete it in the app.
	Failed bool `json:"failed"`
}

const (
	landWait   = 45 * time.Second // how long a delivery may take to show in the transcript
	maxRetries = 3
)

var queueFile = filepath.Join(home, ".local/state/agentd/queue.json")

func (d *daemon) loadQueue() {
	b, err := os.ReadFile(queueFile)
	if err == nil {
		err = json.Unmarshal(b, &d.queue)
	}
	if err != nil && !os.IsNotExist(err) {
		log.Printf("cannot load reply queue: %v", err)
		d.queue = nil // don't overwrite a queue we couldn't read
		return
	}
	if d.queue == nil {
		d.queue = map[string][]*reply{}
	}
}

// Replace the last complete queue only after the new one has been written in full.
func (d *daemon) saveQueue() error {
	dir := filepath.Dir(queueFile)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	f, err := os.CreateTemp(dir, ".queue-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if err = json.NewEncoder(f).Encode(d.queue); err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	return os.Rename(f.Name(), queueFile)
}

// Queue changes, including delivery attempts, take effect only if saved. Hold d.mu.
func (d *daemon) setQueue(id string, replies []*reply) bool {
	if d.queue == nil {
		return false
	}
	old := d.queue
	d.queue = maps.Clone(old)
	if len(replies) == 0 {
		delete(d.queue, id)
	} else {
		d.queue[id] = replies
	}
	if err := d.saveQueue(); err != nil {
		d.queue = old
		log.Printf("cannot save reply queue: %v", err)
		return false
	}
	return true
}

func (d *daemon) setReply(q *reply, next reply) bool {
	old := *q
	*q = next
	if err := d.saveQueue(); err != nil {
		*q = old
		log.Printf("cannot save reply queue: %v", err)
		return false
	}
	return true
}

// userCount is how many of your messages in the session have exactly this text.
func userCount(id, text string) int {
	n := 0
	for _, m := range readTranscript(id).messages {
		if m.Role == "user" && strings.TrimSpace(m.Text) == text {
			n++
		}
	}
	return n
}

func (d *daemon) handleSend(w http.ResponseWriter, r *http.Request) {
	body, ok := decode(r)
	id, prompt := body["ID"], strings.TrimSpace(body["Prompt"])
	if !ok || id == "" || prompt == "" {
		http.Error(w, "need ID and Prompt", http.StatusBadRequest)
		return
	}
	if readTranscript(id).mod.IsZero() {
		http.Error(w, "no such session on this machine", http.StatusNotFound)
		return
	}
	q := &reply{Text: prompt}
	if t := body["Thread"]; threadID.MatchString(t) {
		q.Thread = t
	}
	d.mu.Lock()
	saved := d.setQueue(id, append(d.queue[id], q))
	d.mu.Unlock()
	if !saved {
		http.Error(w, "cannot save reply queue", http.StatusInternalServerError)
		return
	}
	log.Printf("send %s: queued %q", short(id), clip(prompt))

	d.pump(id) // an idle session gets it right away
	d.mu.Lock()
	held := q.Sent.IsZero()
	d.mu.Unlock()
	writeJSON(w, map[string]bool{"queued": held})
}

// handleUnqueue drops a reply that hasn't been delivered yet.
func (d *daemon) handleUnqueue(w http.ResponseWriter, r *http.Request) {
	body, _ := decode(r)
	id, prompt := body["ID"], strings.TrimSpace(body["Prompt"])
	d.mu.Lock()
	defer d.mu.Unlock()
	for i, q := range d.queue[id] {
		if q.Text == prompt && (q.Sent.IsZero() || q.Failed) {
			if !d.setQueue(id, append(d.queue[id][:i:i], d.queue[id][i+1:]...)) {
				http.Error(w, "cannot save reply queue", http.StatusInternalServerError)
				return
			}
			log.Printf("send %s: cancelled %q", short(id), clip(prompt))
			return
		}
	}
	http.Error(w, "already sent", http.StatusConflict)
}

// handleRetry sends a failed reply again.
func (d *daemon) handleRetry(w http.ResponseWriter, r *http.Request) {
	body, _ := decode(r)
	id, prompt := body["ID"], strings.TrimSpace(body["Prompt"])
	d.mu.Lock()
	for _, q := range d.queue[id] {
		if q.Text == prompt && q.Failed {
			if !q.Sent.IsZero() && userCount(id, q.Text) > q.Base {
				break // landed late: let pump acknowledge it instead
			}
			if !d.setReply(q, reply{Text: prompt, Thread: q.Thread}) {
				d.mu.Unlock()
				http.Error(w, "cannot save reply queue", http.StatusInternalServerError)
				return
			}
			log.Printf("send %s: retrying %q", short(id), clip(prompt))
			break
		}
	}
	d.mu.Unlock()
	d.pump(id)
}

// queueLoop keeps every session's queue moving.
func (d *daemon) queueLoop() {
	for range time.Tick(2 * time.Second) {
		d.mu.Lock()
		ids := make([]string, 0, len(d.queue))
		for id := range d.queue {
			ids = append(ids, id)
		}
		d.mu.Unlock()
		for _, id := range ids {
			d.pump(id)
		}
		d.autoResume()
	}
}

// pump moves one session's queue along: drops replies that landed, then delivers the next
// one if the session can take it (or retries one that never showed up).
func (d *daemon) pump(id string) {
	d.pumpMu.Lock() // one delivery at a time
	defer d.pumpMu.Unlock()

	d.mu.Lock()
	for len(d.queue[id]) > 0 {
		q := d.queue[id][0]
		if q.Sent.IsZero() || userCount(id, q.Text) <= q.Base {
			break
		}
		if !d.setQueue(id, d.queue[id][1:]) {
			d.mu.Unlock()
			return
		}
		log.Printf("send %s: landed %q", short(id), clip(q.Text))
	}
	if len(d.queue[id]) == 0 {
		d.mu.Unlock()
		return
	}
	q := d.queue[id][0]
	if q.Failed || time.Since(q.Sent) < landWait {
		d.mu.Unlock()
		return
	}
	d.mu.Unlock()

	a, running := d.find(id)
	if running && (a.Status != "idle" || !answered(readTranscript(id), time.Now())) {
		return // mid-turn: hold it
	}
	if a.Blocked.locked(time.Now()) {
		return // its limit hasn't reset: it would only be refused again (auto-resume sends it then)
	}
	if running && a.Frontend == "background" {
		return // wait for it to exit before resuming
	}

	d.mu.Lock()
	if len(d.queue[id]) == 0 || d.queue[id][0] != q {
		d.mu.Unlock()
		return // cancelled while checking the session
	}
	prev, next := *q, *q
	if q.Tries >= maxRetries {
		next.Failed = true
		if d.setReply(q, next) {
			log.Printf("send %s: failed %q after %d tries; kept for you to retry", short(id), clip(q.Text), q.Tries)
		}
		d.mu.Unlock()
		return
	}
	// Count at delivery, not enqueue: an identical earlier reply may just have landed.
	// Save the attempt first so a restart after sending still checks the transcript.
	if q.Sent.IsZero() {
		next.Base = userCount(id, q.Text)
	}
	next.Tries++
	next.Sent = time.Now()
	saved := d.setReply(q, next)
	d.mu.Unlock()
	if !saved {
		return
	}
	var err error
	if running {
		err = deliver(a, wrapThread(next.Thread, next.Text))
	} else {
		err = resume(id, wrapThread(next.Thread, next.Text))
	}
	if err == nil {
		log.Printf("send %s: delivered %q (try %d, %s)", short(id), clip(next.Text), next.Tries, map[bool]string{true: a.Frontend, false: "resume"}[running])
		return
	}
	if err != errHeld {
		prev.Tries++
		log.Printf("send %s: try %d failed: %v", short(id), prev.Tries, err)
	}
	d.mu.Lock()
	d.setReply(q, prev)
	d.mu.Unlock()
}

// answered says Claude has finished replying to your last message. A reply that just
// landed reads as idle until Claude starts on it (the hooks lag the transcript),
// and sending the next queued reply then would interrupt that turn. So a session whose
// last message from you has no answer yet still counts as busy, for up to two minutes
// (then the turn most likely died without one).
func answered(t transcript, now time.Time) bool {
	return !t.midTurn && (!t.unanswered || now.Sub(t.mod) > 2*time.Minute)
}

func short(id string) string { return id[:min(8, len(id))] }

func clip(s string) string {
	s = strings.Join(strings.Fields(s), " ")
	if len(s) > 40 {
		s = s[:40] + "…"
	}
	return s
}
