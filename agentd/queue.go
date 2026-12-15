package main

import (
	"encoding/json"
	"log"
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
	Text  string    `json:"text"`
	Base  int       `json:"base"`  // your messages with this text when queued; one more means it landed
	Sent  time.Time `json:"sent"`  // last delivery attempt
	Tries int       `json:"tries"` // delivery attempts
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
	json.Unmarshal([]byte(readFile(queueFile)), &d.queue)
	if d.queue == nil {
		d.queue = map[string][]*reply{}
	}
}

// saveQueue writes the queue; call with d.mu held.
func (d *daemon) saveQueue() {
	os.MkdirAll(filepath.Dir(queueFile), 0o700)
	b, _ := json.Marshal(d.queue)
	os.WriteFile(queueFile, b, 0o600)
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
	q := &reply{Text: prompt, Base: userCount(id, prompt)}
	d.mu.Lock()
	d.queue[id] = append(d.queue[id], q)
	d.saveQueue()
	d.mu.Unlock()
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
			d.queue[id] = append(d.queue[id][:i:i], d.queue[id][i+1:]...)
			if len(d.queue[id]) == 0 {
				delete(d.queue, id)
			}
			d.saveQueue()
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
			q.Failed, q.Tries, q.Sent = false, 0, time.Time{}
			d.saveQueue()
			log.Printf("send %s: retrying %q", short(id), clip(prompt))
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
		log.Printf("send %s: landed %q", short(id), clip(q.Text))
		d.queue[id] = d.queue[id][1:]
	}
	if len(d.queue[id]) == 0 {
		delete(d.queue, id)
		d.saveQueue()
		d.mu.Unlock()
		return
	}
	q := d.queue[id][0]
	waiting := !q.Sent.IsZero() && time.Since(q.Sent) < landWait
	d.mu.Unlock()
	if waiting {
		return // delivered; give it time to reach the transcript
	}

	a, running := d.find(id)
	if running && (a.Status != "idle" || !answered(readTranscript(id), time.Now())) {
		return // mid-turn: hold it
	}
	if a.Blocked.locked(time.Now()) {
		return // its limit hasn't reset: it would only be refused again (auto-resume sends it then)
	}
	if q.Failed {
		return
	}
	if q.Tries >= maxRetries {
		log.Printf("send %s: failed %q after %d tries; kept for you to retry", short(id), clip(q.Text), q.Tries)
		d.mu.Lock()
		q.Failed = true
		d.saveQueue()
		d.mu.Unlock()
		return
	}
	var err error
	if running {
		err = deliver(a, q.Text)
	} else {
		err = resume(id, q.Text)
	}
	if err == errHeld {
		return
	}
	d.mu.Lock()
	q.Tries++
	if err == nil {
		q.Sent = time.Now()
		log.Printf("send %s: delivered %q (try %d, %s)", short(id), clip(q.Text), q.Tries, map[bool]string{true: a.Frontend, false: "resume"}[running])
	} else {
		log.Printf("send %s: try %d failed: %v", short(id), q.Tries, err)
	}
	d.saveQueue()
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
