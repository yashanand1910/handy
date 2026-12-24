package main

import (
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// StoreKit can finish after the push-to-start token arrives. The next tick must
// still start the activity even if the session hasn't changed in between.
func TestActivityWaitsForRelayProof(t *testing.T) {
	prevFile := stateFile
	prevProof, _ := relayProof.Load().(string)
	t.Cleanup(func() {
		stateFile = prevFile
		relayProof.Store(prevProof)
	})
	stateFile = filepath.Join(t.TempDir(), "push.json")
	relayProof.Store("")
	var sent atomic.Int32
	relay := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		sent.Add(1)
		w.WriteHeader(http.StatusOK)
	}))
	defer relay.Close()
	d := &daemon{apns: &apnsClient{relay: relay.URL}}
	phone := d.device("phone")
	phone.Start = "phone-start"
	tick := func() { d.pushTo("phone", *phone, Summary{Working: 1}, true, false) }
	tick()
	if !phone.Started.IsZero() || phone.sum != nil || sent.Load() != 0 {
		t.Fatal("marked the activity as sent before the app registered its proof")
	}
	r := httptest.NewRequest("POST", "/push", strings.NewReader(`{"Kind":"start","Device":"phone","Token":"phone-start","Proof":"test-proof"}`))
	d.handlePush(httptest.NewRecorder(), r)
	tick()
	tick()
	if phone.Started.IsZero() || sent.Load() != 1 {
		t.Fatalf("expected exactly one start after registration, got %d", sent.Load())
	}
}

// A card just started hasn't handed over its update token. An "ended" then is about some
// other card (the app ending extras, or not listing the new one yet): acting on it would
// start a second card next to the first.
func TestEndedDoesntRestartACardJustStarted(t *testing.T) {
	prevFile := stateFile
	t.Cleanup(func() { stateFile = prevFile })
	stateFile = filepath.Join(t.TempDir(), "push.json")
	d := &daemon{}
	phone := d.device("phone")
	ended := func(token string) {
		r := httptest.NewRequest("POST", "/push", strings.NewReader(`{"Kind":"ended","Device":"phone","Token":"`+token+`"}`))
		d.handlePush(httptest.NewRecorder(), r)
	}
	for _, c := range []struct {
		name, update, token string
		age                 time.Duration
		gone                bool
	}{
		{"old card's token, new one not in yet", "", "old-card", time.Second, false},
		{"none listed, new one not in yet", "", "-", time.Second, false},
		{"none listed, token just in", "new-card", "-", time.Second, false},
		{"the new card swiped away", "new-card", "new-card", time.Second, true},
		{"none listed, long after", "new-card", "-", time.Hour, true},
		{"never handed over its token", "", "-", time.Hour, true},
	} {
		phone.Update, phone.Started = c.update, time.Now().Add(-c.age)
		ended(c.token)
		if gone := phone.Started.IsZero(); gone != c.gone {
			t.Errorf("%s: gone = %v, want %v", c.name, gone, c.gone)
		}
	}
}
