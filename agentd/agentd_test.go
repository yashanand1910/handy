package main

import (
	"bufio"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"math/big"
	"strings"
	"testing"
)

func TestTranscriptProgress(t *testing.T) {
	jsonl := `{"type":"user","message":{"content":"fix the flake"}}
{"type":"user","isMeta":true,"message":{"content":"<system-reminder>x</system-reminder>"}}
{"type":"assistant","message":{"stop_reason":"tool_use","content":[{"type":"tool_use","name":"TodoWrite","input":{"todos":[{"content":"Reproduce","activeForm":"Reproducing","status":"completed"},{"content":"Fix","activeForm":"Fixing the race","status":"in_progress"},{"content":"Test","activeForm":"Testing","status":"pending"}]}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","content":"ok"}]}}
{"type":"assistant","message":{"stop_reason":"tool_use","content":[{"type":"tool_use","name":"Bash","input":{"command":"go test ./...","description":"Run tests"}}]}}
{"type":"ai-title","aiTitle":"Flaky test"}
`
	tr := parseTranscript(bufio.NewReader(strings.NewReader(jsonl)))
	if tr.title != "Flaky test" || tr.prompt != "fix the flake" || tr.done != 1 || tr.total != 3 ||
		tr.activity != "Fixing the race" || !tr.midTurn {
		t.Fatalf("got %+v", tr)
	}
	if len(tr.messages) != 3 || tr.messages[2].Role != "tool" || tr.messages[2].Text != "Bash: Run tests" {
		t.Fatalf("messages %+v", tr.messages)
	}
}

func TestAPNsJWT(t *testing.T) {
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	c := &apnsClient{keyID: "K", teamID: "T", key: key}
	jwt, err := c.token()
	if err != nil {
		t.Fatal(err)
	}
	parts := strings.Split(jwt, ".")
	sig, _ := base64.RawURLEncoding.DecodeString(parts[2])
	sum := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	r, s := new(big.Int).SetBytes(sig[:32]), new(big.Int).SetBytes(sig[32:])
	if len(sig) != 64 || !ecdsa.Verify(&key.PublicKey, sum[:], r, s) {
		t.Fatal("bad ES256 signature")
	}
}

func TestFinishedUntilSeen(t *testing.T) {
	d := newDaemon("t")
	d.track([]Agent{{ID: "a", Title: "Fix flake", Status: "working"}, {ID: "b", Status: "idle"}})
	d.track([]Agent{{ID: "a", Title: "Fix flake", Status: "idle"}, {ID: "b", Status: "idle"}})
	if s := summarize([]Agent{{ID: "a", Status: "idle"}}, d.unseen); s.Finished != 1 || s.Title != "Fix flake" {
		t.Fatalf("after finishing: %+v", s)
	}
	d.handleSeen(nil, nil)
	if !d.seen || len(d.unseen) != 0 {
		t.Fatalf("after seen: %v %v", d.seen, d.unseen)
	}
}
