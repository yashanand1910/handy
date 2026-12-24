package main

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// Summary is the Live Activity's ContentState (Handy's AgentsAttributes.ContentState).
type Summary struct {
	Working    int    `json:"working"`
	Waiting    int    `json:"waiting"`
	Finished   int    `json:"finished"` // finished since the app was last opened
	Title      string `json:"title"`
	Step       string `json:"step"`
	Done       int    `json:"done"`
	Total      int    `json:"total"`
	Queued     int    `json:"queued"`     // replies waiting for a turn to end, every session
	Background int    `json:"background"` // sessions idle but waiting on background tasks
	Blocked    int    `json:"blocked"`    // sessions waiting for a plan's limit to reset
	Sessions   []Line `json:"sessions"`   // the lead first, then a few more, for the activity's rows

	asking int // of Waiting, the ones whose turn ended on a question (not a permission prompt)
}

// Line is one session on the Live Activity.
type Line struct {
	Title  string `json:"title"`
	Status string `json:"status"` // working | waiting (needs you) | blocked (a plan's limit) | background (waiting on its tasks) | done (finished, not yet seen) | idle
	Step   string `json:"step"`
	Done   int    `json:"done"`
	Total  int    `json:"total"`
	Queued int    `json:"queued"`
	Since  int64  `json:"since,omitempty"` // when that status began (Agent.Since), for its timer
	Until  int64  `json:"until,omitempty"` // blocked: when its limit resets, for a countdown
	// Steps: the latest tool steps of this turn, oldest first; for one in the background,
	// the tasks it waits on (not when it needs you: then Step, what it asks, is its line).
	// The app shows the ones there's room for.
	Steps []string `json:"steps,omitempty"`
}

// activitySteps is the most steps the Live Activity gets, across all its sessions: more
// than it ever has room for, and few enough to keep the payload small.
const activitySteps = 6

// shareSteps trims each session's steps (oldest first) to n in all, round robin from the
// newest: every session keeps its latest step before any keeps a second.
func shareSteps(steps [][]string, n int) [][]string {
	keep := make([]int, len(steps))
	for more := true; more && n > 0; {
		more = false
		for i := range steps {
			if n > 0 && keep[i] < len(steps[i]) {
				keep[i]++
				n--
				more = true
			}
		}
	}
	out := make([][]string, len(steps))
	for i, st := range steps {
		if keep[i] > 0 {
			out[i] = st[len(st)-keep[i]:]
		}
	}
	return out
}

// turnSteps is the last few tool steps since your latest message (the turn in progress, or
// the one that just finished).
func turnSteps(msgs []Message) []string {
	var steps []string
	for i := len(msgs) - 1; i >= 0 && msgs[i].Role != "user"; i-- {
		if msgs[i].Role == "tool" {
			steps = append([]string{shorten(msgs[i].Text, 50)}, steps...)
			if len(steps) == activitySteps {
				break
			}
		}
	}
	return steps
}

// shorten cuts s to n characters (not bytes), with an ellipsis.
func shorten(s string, n int) string {
	if r := []rune(s); len(r) > n {
		return string(r[:n-1]) + "…"
	}
	return s
}

// activityLines is how many sessions the Live Activity gets (the payload must stay under
// 4KB); it lists as many as fit.
const activityLines = 6

// activity is this machine's Live Activity on one device: every iPhone and iPad gets its own,
// so one device's card ending (or never being there) can't start another on a different one.
type activity struct {
	Start   string    `json:"start"`   // the device's push-to-start token
	Update  string    `json:"update"`  // its running activity, if any
	Started time.Time `json:"started"` // when we started the activity that may still be showing; zero once it's gone
	sum     *Summary  // what it shows (the last update sent)
	sent    time.Time // when that went out
}

// startGrace is how long a started card gets to show up and hand over its update token.
const startGrace = 2 * time.Minute

// pushState is what the app registered via /push, kept across restarts.
type pushState struct {
	// By device (the app's identifierForVendor; "" for apps that don't say)
	Activities map[string]*activity `json:"activities,omitempty"`
	Devices    []string             `json:"devices"`       // the app's tokens for ordinary notifications
	URL        string               `json:"url"`           // how the app reaches this agentd, for replies from a notification
	Ops        map[string]string    `json:"ops,omitempty"` // op id -> its Live Activity's update token (ops.go)
	// Kept across restarts, so the Live Activity still lists what you haven't read
	Unseen map[string]string `json:"unseen,omitempty"` // daemon.unseen
	Read   map[string]string `json:"read,omitempty"`   // daemon.read
	// The App Store app's app transaction (signed by Apple): what the push relay asks for,
	// when there's no APNs key here
	Proof string `json:"proof,omitempty"`
}

var stateFile = filepath.Join(home, ".local/state/agentd/push.json")

func (d *daemon) loadPush() {
	json.Unmarshal([]byte(readFile(stateFile)), &d.push)
	if d.push.Unseen != nil {
		d.unseen = d.push.Unseen
	}
	if d.push.Read != nil {
		d.read = d.push.Read
	}
	relayProof.Store(d.push.Proof)
}

// device is the activity of the device that registered dev, made on first use.
func (d *daemon) device(dev string) *activity {
	if d.push.Activities == nil {
		d.push.Activities = map[string]*activity{}
	}
	if d.push.Activities[dev] == nil {
		d.push.Activities[dev] = &activity{}
	}
	return d.push.Activities[dev]
}

func (d *daemon) savePush() {
	d.push.Unseen, d.push.Read = d.unseen, d.read
	os.MkdirAll(filepath.Dir(stateFile), 0o700)
	b, _ := json.Marshal(d.push)
	os.WriteFile(stateFile, b, 0o600)
}

func (d *daemon) handlePush(w http.ResponseWriter, r *http.Request) {
	body, ok := decode(r)
	if !ok || body["Token"] == "" {
		http.Error(w, "need Kind and Token", http.StatusBadRequest)
		return
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if p := body["Proof"]; p != "" && p != d.push.Proof {
		d.push.Proof = p
		relayProof.Store(p)
	}
	switch body["Kind"] {
	case "device":
		if !slices.Contains(d.push.Devices, body["Token"]) {
			log.Printf("notifications: device %s registered", shorten(body["Token"], 8))
			d.push.Devices = append(d.push.Devices, body["Token"])
			if n := len(d.push.Devices); n > 8 { // your devices, not an ever-growing list
				d.push.Devices = d.push.Devices[n-8:]
			}
		}
		d.push.URL = "https://" + r.Host
	case "start", "update":
		t, a := body["Token"], d.device(body["Device"])
		// A token is one device's: if another entry has it (an older app that didn't say
		// which device it is), that entry was this device, and keeping it would start two cards
		for dev, o := range d.push.Activities {
			if o != a && (o.Start == t || o.Update == t) {
				delete(d.push.Activities, dev)
			}
		}
		if body["Kind"] == "start" {
			a.Start = t
		} else if a.Update != t {
			log.Printf("live activity token from %s", deviceName(body["Device"]))
			a.Update = t
			a.sum = nil // send the current state to the new activity
		}
	case "op":
		if d.push.Ops == nil {
			d.push.Ops = map[string]string{}
		}
		d.push.Ops[body["Label"]] = body["Token"]
	case "ended":
		// You dismissed the activity (or iOS ended it): start a new one on the next change.
		// A token that isn't the current activity's is an older one leaving the Lock Screen:
		// the current one stays ("-": whichever, older apps; no token yet: can't tell, so gone).
		// Only that device's: the iPad having no card says nothing about the phone's.
		// Just after a start, only the current token counts: the new card may not be listed
		// yet, or have handed its token over, and starting again would put a second beside it.
		a, t := d.device(body["Device"]), body["Token"]
		if t != "-" && a.Update != "" && t != a.Update || t != a.Update && time.Since(a.Started) < startGrace {
			return
		}
		if a.Update != "" || !a.Started.IsZero() {
			log.Printf("live activity ended on %s", deviceName(body["Device"]))
		}
		a.Update, a.Started, a.sum = "", time.Time{}, nil
	default:
		http.Error(w, "Kind is device, start, update, op or ended", http.StatusBadRequest)
		return
	}
	d.savePush()
}

// track notes sessions that finish (busy, then idle) so the Live Activity keeps showing them
// until you read them in the app (POST /seen), like the app's unread dot.
func (d *daemon) track(agents []Agent) (notices []notice) {
	d.mu.Lock()
	defer d.mu.Unlock()
	changed := false
	now := map[string]string{}
	for _, a := range agents {
		now[a.ID] = a.Status
		before := d.status[a.ID]
		// Finished: it was busy at the last look, or (a turn shorter than the 3s between
		// looks) it's idle with a reply from Claude that wasn't there before
		last, known := d.lastMsg[a.ID]
		d.lastMsg[a.ID] = a.Last
		quick := before == "idle" && known && a.Last != last && a.lastRole == "assistant"
		// Not while it waits on its background tasks: it isn't done until they wake it. Nor
		// when a plan's limit stopped it: that's a pause, not the end
		if a.Status == "idle" && len(a.Background) == 0 && a.Blocked == nil && ((before != "" && before != "idle") || quick) {
			// Not if you've read its reply already (the app can get it before this look)
			if d.read[a.ID] != a.Last {
				d.unseen[a.ID] = a.name()
				changed = true
			}
			notices = append(notices, notice{a, "finished"})
		}
		if a.Status == "waiting" && before != "waiting" {
			notices = append(notices, notice{a, "waiting"})
		}
		// Newly blocked (not one agentd finds blocked as it starts)
		if a.blockedID != "" && before != "" && d.blocked[a.ID] != a.blockedID {
			notices = append(notices, notice{a, "blocked"})
		}
		if a.blockedID == "" {
			delete(d.blocked, a.ID)
		} else {
			d.blocked[a.ID] = a.blockedID
		}
		if _, ok := d.unseen[a.ID]; ok && a.Status != "idle" {
			delete(d.unseen, a.ID)
			changed = true
		}
	}
	// Closed sessions leave the list
	for _, m := range []map[string]string{d.unseen, d.read} {
		for id := range m {
			if _, ok := now[id]; !ok {
				delete(m, id)
				changed = true
			}
		}
	}
	for _, m := range []map[string]string{d.lastMsg, d.blocked} {
		for id := range m {
			if _, ok := now[id]; !ok {
				delete(m, id)
			}
		}
	}
	d.status = now
	if changed {
		d.savePush()
	}
	return notices
}

// notice is a session that just finished or started needing you: worth a notification.
type notice struct {
	a    Agent
	kind string // finished | waiting | blocked
}

// notify sends a notice to every registered device, as a notification you can reply to
// (category SESSION; the app's notification extension shows the chat).
func (d *daemon) notify(n notice) {
	d.mu.Lock()
	devices, url := append([]string(nil), d.push.Devices...), d.push.URL
	d.mu.Unlock()
	body := n.a.Activity
	switch {
	case n.kind == "finished":
		body = lastReply(n.a.ID)
	case n.kind == "blocked" && n.a.Blocked != nil:
		body = "Paused: " + n.a.Blocked.Message + " · " + n.a.Blocked.until(time.Now())
	}
	if body == "" {
		body = map[string]string{"finished": "Finished", "waiting": "Needs you"}[n.kind]
	}
	payload := map[string]any{
		"aps": map[string]any{
			"alert": map[string]string{
				"title":    firstLine(n.a.name()),
				"subtitle": d.name + " · " + filepath.Base(n.a.Cwd),
				"body":     body,
			},
			"sound":     "default",
			"category":  "SESSION",
			"thread-id": n.a.ID,
		},
		"host": d.name, "url": url, "session": n.a.ID, "kind": n.kind,
	}
	log.Printf("notify %s: %s, to %d device(s)", short(n.a.ID), n.kind, len(devices))
	for _, t := range devices {
		if err := d.apns.sendAs("alert", t, payload, true); err == errBadToken {
			d.mu.Lock()
			d.push.Devices = slices.DeleteFunc(d.push.Devices, func(x string) bool { return x == t })
			d.savePush()
			d.mu.Unlock()
		} else if err != nil {
			log.Printf("notify: %v", err)
		}
	}
}

// lastReply is the start of Claude's newest message, for a notification body.
func lastReply(id string) string {
	msgs := readTranscript(id).messages
	for i := len(msgs) - 1; i >= 0; i-- {
		if msgs[i].Role == "assistant" {
			s := strings.Join(strings.Fields(msgs[i].Text), " ")
			if len(s) > 280 {
				s = s[:280] + "…"
			}
			return s
		}
	}
	return ""
}

// handleSeen: you read a session in the app up to a message ({"Session", "Message"}): it
// leaves the Live Activity. Without a session (an older app, on opening): all of them.
func (d *daemon) handleSeen(w http.ResponseWriter, r *http.Request) {
	var body map[string]string
	json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&body)
	d.mu.Lock()
	defer d.mu.Unlock()
	if id := body["Session"]; id != "" {
		delete(d.unseen, id)
		d.read[id] = body["Message"]
	} else {
		d.unseen = map[string]string{}
	}
	d.savePush()
}

func summarize(agents []Agent, unseen map[string]string) Summary {
	var s Summary
	var lead *Agent
	// A turn that ended on a question for you needs you, like a permission prompt: the
	// question is its step
	agents = slices.Clone(agents)
	for i := range agents {
		if a := &agents[i]; a.Status == "idle" && a.Asks != "" {
			a.Status, a.Activity = "waiting", a.Asks
			s.asking++
		}
	}
	for i := range agents {
		a := &agents[i]
		switch a.Status {
		case "waiting":
			s.Waiting++
			if lead == nil || lead.Status != "waiting" {
				lead = a
			}
		case "working":
			s.Working++
			if lead == nil {
				lead = a // agents are newest first
			}
		}
	}
	if lead != nil {
		s.Title = lead.Title
		if s.Title == "" {
			s.Title = lead.Prompt
		}
		s.Title = firstLine(s.Title)
		s.Step, s.Done, s.Total = lead.Activity, lead.Done, lead.Total
	}
	// A finished one that needs you counts once, as needing you; one waiting on background
	// tasks, once, as background
	for id := range unseen {
		if !slices.ContainsFunc(agents, func(a Agent) bool {
			return a.ID == id && (a.Asks != "" || a.Status == "idle" && len(a.Background) > 0)
		}) {
			s.Finished++
		}
	}
	for _, a := range agents {
		switch {
		case a.Blocked != nil:
			s.Blocked++
		case a.Status == "idle" && len(a.Background) > 0:
			s.Background++
		}
	}
	// Rows: waiting first, then working, then waiting on background tasks, then finished you
	// haven't seen; newest first within
	var ids []string
	for _, want := range []string{"waiting", "working", "blocked", "background", "done"} {
		for _, a := range agents {
			status := a.Status
			if a.Blocked != nil {
				status = "blocked"
			} else if status == "idle" && len(a.Background) > 0 {
				status = "background"
			} else if _, ok := unseen[a.ID]; ok && status == "idle" {
				status = "done"
			}
			if status != want || len(s.Sessions) == activityLines {
				continue
			}
			title := a.Title
			if title == "" {
				title = a.Prompt
			}
			step, until := a.Activity, int64(0)
			switch status {
			case "background":
				step = a.Background[len(a.Background)-1]
			case "blocked":
				step, until = "Paused: "+a.Blocked.Message, a.Blocked.ResetsAt
			}
			s.Sessions = append(s.Sessions, Line{Title: shorten(firstLine(title), 48), Status: status, Step: shorten(step, 60),
				Done: a.Done, Total: a.Total, Queued: len(a.Queued), Since: a.Since, Until: until})
			ids = append(ids, a.ID)
		}
	}
	for _, a := range agents {
		s.Queued += len(a.Queued)
	}
	// What each is doing, step by step (not when it needs you: then what it asks is the line)
	steps := make([][]string, len(ids))
	for i, id := range ids {
		switch s.Sessions[i].Status {
		case "waiting", "blocked":
		case "background":
			for _, b := range agents[slices.IndexFunc(agents, func(a Agent) bool { return a.ID == id })].Background {
				steps[i] = append(steps[i], shorten(b, 50))
			}
		default:
			steps[i] = turnSteps(readTranscript(id).messages)
		}
	}
	for i, st := range shareSteps(steps, activitySteps) {
		s.Sessions[i].Steps = st
	}
	if lead == nil {
		for _, a := range agents { // newest finished session leads
			if t, ok := unseen[a.ID]; ok {
				s.Title = firstLine(t)
				break
			}
		}
	}
	return s
}

// sameShape reports whether two summaries differ only in their words (titles aside): the
// same counts, and the same sessions with the same status and progress.
// soonBlocked counts the blocked sessions that continue by themselves within 6 hours: the
// card stays up for their countdown (a weekly limit's days-long wait doesn't hold it).
func soonBlocked(agents []Agent) int {
	n := 0
	for _, a := range agents {
		if b := a.Blocked; b != nil && b.AutoResume && time.Until(time.Unix(b.ResetsAt, 0)) < 6*time.Hour {
			n++
		}
	}
	return n
}

func (s Summary) sameShape(o Summary) bool {
	if s.Blocked != o.Blocked || s.Working != o.Working || s.Waiting != o.Waiting || s.Finished != o.Finished || s.Queued != o.Queued ||
		s.Background != o.Background || len(s.Sessions) != len(o.Sessions) {
		return false
	}
	for i, a := range s.Sessions {
		b := o.Sessions[i]
		if a.Title != b.Title || a.Status != b.Status || a.Done != b.Done || a.Total != b.Total || a.Queued != b.Queued || a.Since != b.Since {
			return false
		}
	}
	return true
}

// pushLoop starts this machine's Live Activity when a session gets busy, keeps it current,
// and ends it once everything is idle and the app has seen what finished.
// activityLull is how long everything must stay idle (and seen) before the Live Activity ends.
const activityLull = 10 * time.Minute

func (d *daemon) pushLoop() {
	if d.apns == nil {
		log.Printf("no APNs key in %s, Live Activity off", confDir)
		return
	}
	for range time.Tick(3 * time.Second) {
		agents := d.sessions()
		for _, n := range d.track(agents) {
			go d.notify(n)
		}

		d.mu.Lock()
		s := summarize(agents, d.unseen)
		unseen := len(d.unseen)
		d.mu.Unlock()
		// A question you've seen doesn't keep the activity up by itself: you might never answer
		active := s.Working+s.Waiting-s.asking+s.Background+unseen+soonBlocked(agents) > 0
		// A chat goes quiet between every turn; the activity only ends after a real lull,
		// since starting a new one is limited (and would flicker).
		d.mu.Lock()
		if active {
			d.quietSince = time.Time{}
		} else if d.quietSince.IsZero() {
			d.quietSince = time.Now()
		}
		lull := !active && time.Since(d.quietSince) > activityLull
		devs := map[string]activity{}
		for dev, a := range d.push.Activities {
			// iOS ends a Live Activity after 8 hours at most; past that, updates go nowhere
			if !a.Started.IsZero() && time.Since(a.Started) > 8*time.Hour {
				a.Update, a.Started, a.sum = "", time.Time{}, nil
			}
			devs[dev] = *a
		}
		d.mu.Unlock()
		for dev, a := range devs {
			d.pushTo(dev, a, s, active, lull)
		}
	}
}

// pushTo brings one device's Live Activity up to date with s: starts, updates or ends it.
func (d *daemon) pushTo(dev string, a activity, s Summary, active, lull bool) {
	if a.sum != nil && reflect.DeepEqual(*a.sum, s) && !(lull && a.Update != "") {
		return
	}
	var event, token string
	switch {
	case a.Update != "" && !lull:
		event, token = "update", a.Update
	case a.Update != "":
		event, token = "end", a.Update
	// One at a time: until the device hands over the started one's token (the app does
	// when iOS wakes it, or when you open it) or says it's gone, starting another would
	// only stack a second card next to it
	case active && a.Start != "" && a.Started.IsZero():
		event, token = "start", a.Start
	default:
		return
	}

	// Every push wakes the phone. A step ticking by (only the words changed, no count and
	// no session's status or progress) can wait: those go at most every 10 seconds
	if event == "update" && a.sum != nil && time.Since(a.sent) < 10*time.Second && a.sum.sameShape(s) {
		return
	}

	// Notifications do the alerting; the activity alerts only when it starts (ActivityKit
	// requires it), silently. Every push goes at priority 10: iOS holds priority 5 ones back
	// and batches them, so the card fell minutes behind the work (the app asks for frequent
	// updates, and the throttle above keeps within that budget).
	err := d.apns.send(token, d.payload(event, s, event == "start"), true)
	if err == errAwaitingProof {
		return // retry on the next tick without recording a successful start
	}
	if event != "update" {
		log.Printf("live activity %s on %s: %v", event, deviceName(dev), err)
	}

	d.mu.Lock()
	defer d.mu.Unlock()
	p := d.push.Activities[dev]
	if p == nil { // gone meanwhile (its token turned up under another device)
		return
	}
	switch {
	case err == errBadToken && event == "start":
		p.Start = ""
	case err == nil && event == "start":
		p.Started = time.Now()
	case p.Update != a.Update: // a new activity's token came in meanwhile: that one's current
	case err == errBadToken || (err == nil && event == "end"):
		p.Update, p.Started = "", time.Time{} // gone; the next busy spell starts a new one
	}
	if err == nil || err == errBadToken {
		p.sent, p.sum = time.Now(), &s
	} else {
		log.Printf("apns %s: %v", event, err)
	}
	d.savePush()
}

// deviceName names a device in the log by the start of its id.
func deviceName(dev string) string {
	if dev == "" {
		return "the phone"
	}
	return "device " + short(dev)
}

// payload builds the APNs body.
func (d *daemon) payload(event string, s Summary, alert bool) map[string]any {
	aps := map[string]any{
		"timestamp":     time.Now().Unix(),
		"event":         event,
		"content-state": s,
	}
	switch event {
	case "start":
		aps["attributes-type"] = "AgentsAttributes"
		// started: of two cards, the app keeps the newer one, which is the one updated
		attrs := map[string]any{"host": d.name, "started": time.Now().Unix()}
		// The app tells machines apart by address: two can share a name
		d.mu.Lock()
		if d.push.URL != "" {
			attrs["url"] = d.push.URL
		}
		d.mu.Unlock()
		aps["attributes"] = attrs
	case "end":
		// Gone at once: an ended activity can't be updated, so one left showing "All quiet"
		// would sit beside the new one the next busy spell starts
		aps["dismissal-date"] = time.Now().Unix()
	}
	if alert {
		body := s.Title
		if s.Waiting > 0 {
			body = fmt.Sprintf("%d needs you: %s", s.Waiting, s.Title)
		}
		aps["alert"] = map[string]string{"title": d.name, "body": body} // no sound: silent
	}
	return map[string]any{"aps": aps}
}

// apnsClient signs requests with the team's APNs auth key (token-based auth).
type apnsClient struct {
	keyID, teamID, topic, host string
	relay                      string // set instead of a key: pushes go to Handy's relay
	key                        *ecdsa.PrivateKey

	mu     sync.Mutex
	jwt    string
	issued time.Time
}

// Bound the whole exchange (including the response body) for direct and relayed pushes.
var pushHTTP = &http.Client{Timeout: 15 * time.Second}
var errAwaitingProof = fmt.Errorf("waiting for app transaction")
var errBadToken = fmt.Errorf("device token rejected")

// loadAPNs reads ~/.config/agentd/apns.p8 and apns.env (APNS_KEY_ID, APNS_TEAM_ID, optional
// APNS_TOPIC and APNS_HOST). TestFlight and App Store builds use production APNs.
func loadAPNs() *apnsClient {
	env := map[string]string{
		"APNS_TOPIC": "dev.yashanand.handy",
		"APNS_HOST":  "api.push.apple.com",
	}
	for _, line := range strings.Split(readFile(filepath.Join(confDir, "apns.env")), "\n") {
		if k, v, ok := strings.Cut(strings.TrimSpace(line), "="); ok && !strings.HasPrefix(k, "#") {
			env[strings.TrimSpace(k)] = strings.Trim(strings.TrimSpace(v), `"'`)
		}
	}
	block, _ := pem.Decode([]byte(readFile(filepath.Join(confDir, "apns.p8"))))
	if block == nil || env["APNS_KEY_ID"] == "" || env["APNS_TEAM_ID"] == "" {
		// No key of our own: the App Store app's pushes go through its relay
		return &apnsClient{relay: settings.Relay, topic: "dev.yashanand.handy"}
	}
	k, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	key, ok := k.(*ecdsa.PrivateKey)
	if err != nil || !ok {
		log.Printf("apns.p8 isn't an EC private key: %v", err)
		return nil
	}
	return &apnsClient{keyID: env["APNS_KEY_ID"], teamID: env["APNS_TEAM_ID"],
		topic: env["APNS_TOPIC"], host: env["APNS_HOST"], key: key}
}

// token returns the provider JWT, refreshed every 50 minutes (APNs rejects ones over an hour old).
func (c *apnsClient) token() (string, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if time.Since(c.issued) < 50*time.Minute {
		return c.jwt, nil
	}
	enc := base64.RawURLEncoding.EncodeToString
	header, _ := json.Marshal(map[string]string{"alg": "ES256", "kid": c.keyID})
	claims, _ := json.Marshal(map[string]any{"iss": c.teamID, "iat": time.Now().Unix()})
	unsigned := enc(header) + "." + enc(claims)
	sum := sha256.Sum256([]byte(unsigned))
	r, s, err := ecdsa.Sign(rand.Reader, c.key, sum[:])
	if err != nil {
		return "", err
	}
	sig := make([]byte, 64)
	r.FillBytes(sig[:32])
	s.FillBytes(sig[32:])
	c.jwt, c.issued = unsigned+"."+enc(sig), time.Now()
	return c.jwt, nil
}

func (c *apnsClient) send(device string, payload any, urgent bool) error {
	return c.sendAs("liveactivity", device, payload, urgent)
}

// sendAs pushes to one device: kind is liveactivity or alert (an ordinary notification).
func (c *apnsClient) sendAs(kind, device string, payload any, urgent bool) error {
	if c.relay != "" {
		return c.sendRelay(kind, device, payload, urgent)
	}
	jwt, err := c.token()
	if err != nil {
		return err
	}
	body, _ := json.Marshal(payload)
	req, _ := http.NewRequest("POST", "https://"+c.host+"/3/device/"+device, bytes.NewReader(body))
	req.Header.Set("authorization", "bearer "+jwt)
	req.Header.Set("apns-push-type", kind)
	topic := c.topic
	if kind == "liveactivity" {
		topic += ".push-type.liveactivity"
	}
	req.Header.Set("apns-topic", topic)
	req.Header.Set("apns-priority", map[bool]string{true: "10", false: "5"}[urgent])
	resp, err := pushHTTP.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusOK {
		return nil
	}
	msg, _ := io.ReadAll(resp.Body)
	if resp.StatusCode == http.StatusGone || bytes.Contains(msg, []byte("BadDeviceToken")) {
		return errBadToken
	}
	return fmt.Errorf("%s: %s", resp.Status, msg)
}

// relayProof is the app's latest app-transaction proof (pushState.Proof), read when sending.
var relayProof atomic.Value

// sendRelay hands a push to Handy's relay, which holds the App Store app's APNs key. It
// forwards to Apple only for the real app (proof: the app transaction Apple signed).
func (c *apnsClient) sendRelay(kind, device string, payload any, urgent bool) error {
	proof, _ := relayProof.Load().(string)
	if proof == "" {
		return errAwaitingProof
	}
	body, _ := json.Marshal(map[string]any{"device": device, "kind": kind, "urgent": urgent,
		"topic": c.topic, "payload": payload, "proof": proof})
	resp, err := pushHTTP.Post(c.relay, "application/json", bytes.NewReader(body))
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	msg, _ := io.ReadAll(resp.Body)
	switch resp.StatusCode {
	case http.StatusOK:
		return nil
	case http.StatusGone:
		return errBadToken
	}
	return fmt.Errorf("relay %s: %s", resp.Status, bytes.TrimSpace(msg))
}
