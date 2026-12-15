package main

import (
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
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
