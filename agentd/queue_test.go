package main

import (
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func testQueue(t *testing.T) (*daemon, string) {
	t.Helper()
	oldHome, oldQueue, oldHosts := home, queueFile, hostDir
	oldAt, oldAgents := scanCache.at, scanCache.val
	t.Cleanup(func() {
		home, queueFile, hostDir = oldHome, oldQueue, oldHosts
		scanCache.at, scanCache.val = oldAt, oldAgents
	})
	home = t.TempDir()
	queueFile, hostDir = filepath.Join(home, "state/queue.json"), home
	path := filepath.Join(home, ".claude/projects/p/s.jsonl")
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	scanCache.at = time.Now().Add(time.Hour)
	scanCache.val = []Agent{{ID: "s", Frontend: "handy", Status: "working"}}
	d := &daemon{}
	d.loadQueue()
	return d, path
}

func queueRequest(handler http.HandlerFunc) int {
	w := httptest.NewRecorder()
	handler(w, httptest.NewRequest("POST", "/", strings.NewReader(`{"ID":"s","Prompt":"yes"}`)))
	return w.Code
}

func TestQueuePersistenceFailure(t *testing.T) {
	d, _ := testQueue(t)
	if code := queueRequest(d.handleSend); code != 200 {
		t.Fatalf("initial send: %d", code)
	}
	good := queueFile
	queueFile = filepath.Dir(good) // a directory: replacing it must fail
	if code := queueRequest(d.handleSend); code < 500 || len(d.queue["s"]) != 1 {
		t.Errorf("failed send: %d, queue length %d", code, len(d.queue["s"]))
	}
	if code := queueRequest(d.handleUnqueue); code < 500 || len(d.queue["s"]) != 1 {
		t.Errorf("failed cancel: %d, queue length %d", code, len(d.queue["s"]))
	}
	if code := queueRequest(d.handleClose); code != http.StatusInternalServerError || len(d.queue["s"]) != 1 {
		t.Errorf("failed close: %d, queue length %d", code, len(d.queue["s"]))
	}
	queueFile = good
	scanCache.val[0].Status = "idle"
	for range maxRetries + 1 {
		d.pump("s") // no socket: delivery fails
	}
	d = &daemon{}
	d.loadQueue()
	q := d.queue["s"][0]
	scanCache.val[0].Status = "working"
	queueFile = filepath.Dir(good)
	if code := queueRequest(d.handleRetry); code < 500 || !q.Failed || q.Tries != maxRetries {
		t.Errorf("failed retry: %d, reply %+v", code, q)
	}
	queueFile = good
	if code := queueRequest(d.handleRetry); code != 200 {
		t.Fatalf("retry: %d", code)
	}
	restarted := &daemon{}
	restarted.loadQueue()
	if qs := restarted.queue["s"]; len(qs) != 1 || qs[0].Failed || qs[0].Tries != 0 {
		t.Fatalf("reloaded queue after retry: %+v", qs)
	}
}

func TestQueueAutoResume(t *testing.T) {
	d, _ := testQueue(t)
	oldResumes, oldFile := resumes, resumeFile
	t.Cleanup(func() { resumes, resumeFile = oldResumes, oldFile })
	resumes, resumeFile = &resumeState{}, filepath.Join(home, "resume.json")
	scanCache.val[0].Blocked = &Blocked{AutoResume: true, ResetsAt: time.Now().Unix() - 30}
	scanCache.val[0].blockedID = "limit"
	good := queueFile
	queueFile = home
	d.autoResume()
	if resumes.Done["limit"] || resumes.Armed["limit"] != "s" || len(d.queue) != 0 {
		t.Fatal("auto-resume consumed the block despite a failed save")
	}
	queueFile = good
	d.autoResume()
	restarted := &daemon{}
	restarted.loadQueue()
	if qs := restarted.queue["s"]; !resumes.Done["limit"] || len(qs) != 1 || qs[0].Text != "Continue." {
		t.Fatal("auto-resume did not retry the save")
	}
}

func TestQueueIdenticalReplies(t *testing.T) {
	d, path := testQueue(t)
	for range 2 {
		if code := queueRequest(d.handleSend); code != 200 {
			t.Fatalf("send: %d", code)
		}
	}
	listener, err := net.Listen("unix", hostSocket("s"))
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	go func() {
		for {
			c, err := listener.Accept()
			if err != nil {
				return
			}
			json.NewEncoder(c).Encode(hostMsg{State: &hostView{Status: "idle"}})
			var cmd hostCmd
			json.NewDecoder(c).Decode(&cmd)
			json.NewEncoder(c).Encode(hostMsg{OK: cmd.Send == "yes"})
			c.Close()
		}
	}()
	const turn = `{"type":"user","message":{"content":"yes"}}
{"type":"assistant","message":{"content":[{"type":"text","text":"done"}],"stop_reason":"end_turn"}}
`
	scanCache.val[0].Status = "idle"
	for i := range 2 {
		scanCache.at = time.Now().Add(time.Hour)
		d.pump("s")
		d = &daemon{}
		d.loadQueue()
		scanCache.at = time.Now().Add(time.Hour)
		d.pump("s") // previous turn alone must not acknowledge this delivery
		if qs := d.queue["s"]; len(qs) != 2-i || qs[0].Sent.IsZero() || qs[0].Tries != 1 {
			t.Fatalf("after delivery %d and restart: %+v", i+1, qs)
		}
		if err := os.WriteFile(path, []byte(strings.Repeat(turn, i+1)), 0o600); err != nil {
			t.Fatal(err)
		}
		good := queueFile
		queueFile = filepath.Dir(good)
		d.pump("s")
		if len(d.queue["s"]) != 2-i {
			t.Fatal("advanced past a reply without saving its acknowledgement")
		}
		queueFile = good
	}
	d.pump("s")
	restarted := &daemon{}
	restarted.loadQueue()
	if len(restarted.queue) != 0 {
		t.Fatalf("landed replies still queued: %+v", restarted.queue)
	}
}
