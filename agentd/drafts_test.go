package main

import (
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestDraftsNewestEditWins(t *testing.T) {
	old := drafts.file
	t.Cleanup(func() { drafts.file, drafts.m = old, nil })
	drafts.file, drafts.m = filepath.Join(t.TempDir(), "drafts.json"), nil

	now := time.Now().UnixMilli()
	_, seen := draftsSince(-1)
	for _, d := range []Draft{{"typed", now - 10}, {"made offline earlier", now - 20}} {
		if err := saveDraft("s", d); err != nil {
			t.Fatal(err)
		}
	}
	b, seen := draftsSince(seen)
	if !strings.Contains(string(b), `"typed"`) {
		t.Fatalf("older edit won: %s", b)
	}
	if b, _ := draftsSince(seen); b != nil {
		t.Fatalf("sent again unchanged: %s", b)
	}
	saveDraft("s", Draft{"", now})
	drafts.m = nil // as after a restart
	if b, _ := draftsSince(-1); !strings.Contains(string(b), `"text":""`) {
		t.Fatalf("clear was lost: %s", b)
	}
	// As the clients send it
	(&daemon{}).handleDraft(httptest.NewRecorder(), httptest.NewRequest("POST", "/draft",
		strings.NewReader(`{"Key":"posted","Text":"hi","At":"1800000000000"}`)))
	if b, _ := draftsSince(-1); !strings.Contains(string(b), `"text":"hi"`) {
		t.Fatalf("post not saved: %s", b)
	}
}
