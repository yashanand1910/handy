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
	"strings"
	"sync"
	"time"
)

// Summary is the Live Activity's ContentState (Handy's AgentsAttributes.ContentState).
type Summary struct {
	Working  int    `json:"working"`
	Waiting  int    `json:"waiting"`
	Finished int    `json:"finished"` // finished since the app was last opened
	Title    string `json:"title"`
	Step     string `json:"step"`
	Done     int    `json:"done"`
	Total    int    `json:"total"`
}

// pushState is what the app registered via /push, kept across restarts.
type pushState struct {
	Start   string    `json:"start"`   // app-wide push-to-start token
	Update  string    `json:"update"`  // this machine's running activity, if any
	Started time.Time `json:"started"` // when we last asked the phone to start one
}

var stateFile = filepath.Join(home, ".local/state/agentd/push.json")

func (d *daemon) loadPush() {
	json.Unmarshal([]byte(readFile(stateFile)), &d.push)
}

func (d *daemon) savePush() {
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
	switch body["Kind"] {
	case "start":
		d.push.Start = body["Token"]
	case "update":
		if d.push.Update != body["Token"] {
			d.push.Update = body["Token"]
			d.lastSum = nil // send the current state to the new activity
		}
	default:
		http.Error(w, "Kind is start or update", http.StatusBadRequest)
		return
	}
	d.savePush()
}

// track notes sessions that finish (busy, then idle) so the Live Activity keeps showing them
// until the app is opened (POST /seen).
func (d *daemon) track(agents []Agent) {
	d.mu.Lock()
	defer d.mu.Unlock()
	now := map[string]string{}
	for _, a := range agents {
		now[a.ID] = a.Status
		if a.Status == "idle" && d.status[a.ID] != "" && d.status[a.ID] != "idle" {
			d.unseen[a.ID] = a.name()
		}
		if a.Status != "idle" {
			delete(d.unseen, a.ID)
		}
	}
	d.status = now
}

func (d *daemon) handleSeen(w http.ResponseWriter, r *http.Request) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if len(d.unseen) > 0 {
		d.unseen = map[string]string{}
		d.seen = true
	}
}

func summarize(agents []Agent, unseen map[string]string) Summary {
	var s Summary
	var lead *Agent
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
	s.Finished = len(unseen)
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

// pushLoop starts this machine's Live Activity when a session gets busy, keeps it current,
// and ends it once everything is idle and the app has seen what finished.
func (d *daemon) pushLoop() {
	if d.apns == nil {
		log.Printf("no APNs key in %s, Live Activity off", confDir)
		return
	}
	for range time.Tick(3 * time.Second) {
		agents := d.sessions()
		d.track(agents)

		d.mu.Lock()
		s := summarize(agents, d.unseen)
		p, last, seen := d.push, d.lastSum, d.seen
		d.seen = false
		d.mu.Unlock()
		active := s.Working+s.Waiting+s.Finished > 0
		if last != nil && *last == s {
			continue
		}

		var event string
		var token string
		switch {
		case p.Update != "" && active:
			event, token = "update", p.Update
		case p.Update != "":
			event, token = "end", p.Update
		case active && p.Start != "" && time.Since(p.Started) > 10*time.Minute:
			event, token = "start", p.Start
		default:
			continue
		}

		// Alert (and wake the screen) only when a session starts needing you.
		urgent := event == "start" || (last != nil && s.Waiting > last.Waiting)
		err := d.apns.send(token, d.payload(event, s, urgent, seen), urgent)

		d.mu.Lock()
		switch {
		case err == errBadToken && event == "start":
			d.push.Start = ""
		case err == errBadToken || (err == nil && event == "end"):
			d.push.Update = "" // the activity is gone; the next busy spell starts a new one
		case err == nil && event == "start":
			d.push.Started = time.Now()
		}
		if err == nil || err == errBadToken {
			d.lastSum = &s
		} else {
			log.Printf("apns %s: %v", event, err)
		}
		d.savePush()
		d.mu.Unlock()
	}
}

// payload builds the APNs body. seen: the app was just opened, so an ending activity goes now.
func (d *daemon) payload(event string, s Summary, alert, seen bool) map[string]any {
	aps := map[string]any{
		"timestamp":     time.Now().Unix(),
		"event":         event,
		"content-state": s,
	}
	switch event {
	case "start":
		aps["attributes-type"] = "AgentsAttributes"
		aps["attributes"] = map[string]string{"host": d.name}
	case "end":
		dismiss := time.Now()
		if !seen {
			dismiss = dismiss.Add(15 * time.Minute)
		}
		aps["dismissal-date"] = dismiss.Unix()
	}
	if alert {
		body := s.Title
		if s.Waiting > 0 {
			body = fmt.Sprintf("%d needs you: %s", s.Waiting, s.Title)
		}
		aps["alert"] = map[string]string{"title": d.name, "body": body}
	}
	return map[string]any{"aps": aps}
}

// apnsClient signs requests with the team's APNs auth key (token-based auth).
type apnsClient struct {
	keyID, teamID, topic, host string
	key                        *ecdsa.PrivateKey

	mu     sync.Mutex
	jwt    string
	issued time.Time
}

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
		return nil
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
	jwt, err := c.token()
	if err != nil {
		return err
	}
	body, _ := json.Marshal(payload)
	req, _ := http.NewRequest("POST", "https://"+c.host+"/3/device/"+device, bytes.NewReader(body))
	req.Header.Set("authorization", "bearer "+jwt)
	req.Header.Set("apns-push-type", "liveactivity")
	req.Header.Set("apns-topic", c.topic+".push-type.liveactivity")
	req.Header.Set("apns-priority", map[bool]string{true: "10", false: "5"}[urgent])
	resp, err := http.DefaultClient.Do(req)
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
