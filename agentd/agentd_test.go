package main

import (
	"bufio"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"fmt"
	"math/big"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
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
		tr.activity != "Fixing the race" || !tr.midTurn || len(tr.todos) != 3 || tr.todos[1] != (Todo{"Fixing the race", "in_progress"}) {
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
	stateFile = filepath.Join(t.TempDir(), "push.json")
	d := newDaemon("t")
	seen := func(body string) {
		d.handleSeen(httptest.NewRecorder(), httptest.NewRequest("POST", "/seen", strings.NewReader(body)))
	}
	d.track([]Agent{{ID: "a", Title: "Fix flake", Status: "working"}, {ID: "b", Status: "working"}})
	d.track([]Agent{{ID: "a", Title: "Fix flake", Status: "idle", Last: "m1"}, {ID: "b", Status: "idle", Last: "m2"}})
	if s := summarize([]Agent{{ID: "a", Status: "idle"}}, d.unseen); s.Finished != 2 || s.Title != "Fix flake" {
		t.Fatalf("after finishing: %+v", s)
	}
	// Reading one chat clears only it, and it stays cleared across a restart
	seen(`{"Session":"a","Message":"m1"}`)
	if d = newDaemon("t"); len(d.unseen) != 1 || d.unseen["b"] == "" || d.read["a"] != "m1" {
		t.Fatalf("after reading a, restarted: unseen %v read %v", d.unseen, d.read)
	}
	// Read before agentd noticed it finished: it doesn't come back
	d.track([]Agent{{ID: "a", Status: "working"}, {ID: "b", Status: "idle", Last: "m2"}})
	seen(`{"Session":"a","Message":"m3"}`)
	d.track([]Agent{{ID: "a", Status: "idle", Last: "m3"}, {ID: "b", Status: "idle", Last: "m2"}})
	if _, ok := d.unseen["a"]; ok {
		t.Fatalf("a came back: %v", d.unseen)
	}
	// A closed session leaves the list; an older app on opening clears them all
	d.track([]Agent{{ID: "a", Status: "idle", Last: "m3"}})
	if len(d.unseen) != 0 || len(d.read) != 1 {
		t.Fatalf("closed b: unseen %v read %v", d.unseen, d.read)
	}
	d.unseen["a"] = "x"
	seen("")
	if len(d.unseen) != 0 {
		t.Fatalf("after seen: %v", d.unseen)
	}
}

// An older activity leaving the Lock Screen mustn't drop the one agentd is updating.
func TestEndedOnlyCurrent(t *testing.T) {
	stateFile = filepath.Join(t.TempDir(), "push.json")
	d := newDaemon("t")
	phone := d.device("phone")
	phone.Update = "new"
	push := func(dev, token string) {
		r := httptest.NewRequest("POST", "/push", strings.NewReader(`{"Kind":"ended","Device":"`+dev+`","Token":"`+token+`"}`))
		d.handlePush(httptest.NewRecorder(), r)
	}
	push("phone", "old")
	if phone.Update != "new" {
		t.Fatalf("an old activity ending dropped the current one")
	}
	// The iPad has no card: that says nothing about the phone's
	push("ipad", "-")
	if phone.Update != "new" {
		t.Fatalf("another device's activity ending dropped the phone's")
	}
	push("phone", "new")
	if phone.Update != "" {
		t.Fatalf("the current activity ending kept its token")
	}
	// Started long ago, but its token never came: whatever ends, it may be that one, so it's gone
	phone.Started = time.Now().Add(-time.Hour)
	push("phone", "whichever")
	if !phone.Started.IsZero() {
		t.Fatalf("an end with no token known kept the started activity")
	}
}

// Each device gets its own push-to-start token; one an older app registered without saying
// which device moves to the device that registers it again.
func TestStartPerDevice(t *testing.T) {
	stateFile = filepath.Join(t.TempDir(), "push.json")
	d := newDaemon("t")
	d.loadPush()
	push := func(dev, token string) {
		r := httptest.NewRequest("POST", "/push", strings.NewReader(`{"Kind":"start","Device":"`+dev+`","Token":"`+token+`"}`))
		d.handlePush(httptest.NewRecorder(), r)
	}
	push("", "phone-start")
	push("ipad", "ipad-start")
	push("phone", "phone-start")
	if len(d.push.Activities) != 2 || d.device("phone").Start != "phone-start" || d.device("ipad").Start != "ipad-start" {
		t.Fatalf("activities: %+v", d.push.Activities)
	}
}

func TestTranscriptIncremental(t *testing.T) {
	jsonl := `{"type":"user","uuid":"u1","message":{"content":"fix the flake"}}
{"type":"assistant","uuid":"a1","message":{"stop_reason":"tool_use","content":[{"type":"tool_use","name":"TodoWrite","input":{"todos":[{"content":"Fix","activeForm":"Fixing","status":"in_progress"}]}}]}}
{"type":"assistant","uuid":"a2","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"Done."}]}}
`
	defer func(h string) { home = h }(home)
	home = t.TempDir()
	dir := filepath.Join(home, ".claude/projects/p")
	os.MkdirAll(dir, 0o700)
	path := filepath.Join(dir, "s1.jsonl")
	cut := strings.Index(jsonl, `"Done.`) // mid-line: the partial line must wait
	os.WriteFile(path, []byte(jsonl[:cut]), 0o600)
	if first := readTranscript("s1"); len(first.messages) != 2 || !first.midTurn {
		t.Fatalf("first read: %+v", first)
	}
	os.WriteFile(path, []byte(jsonl), 0o600)
	os.Chtimes(path, time.Now().Add(time.Second), time.Now().Add(time.Second))
	got, want := readTranscript("s1"), parseTranscript(bufio.NewReader(strings.NewReader(jsonl)))
	got.mod, want.mod = time.Time{}, time.Time{}
	if fmt.Sprint(got) != fmt.Sprint(want) || len(got.messages) != 3 {
		t.Fatalf("incremental %+v\nfull %+v", got, want)
	}
}

func TestPlanTokenTotals(t *testing.T) {
	defer func(h string, files map[string]fileUsage) { home, usageCache.files = h, files }(home, usageCache.files)
	home, usageCache.files = t.TempDir(), nil
	now := time.Now().UTC()
	write := func(name, text string) {
		t.Helper()
		path := filepath.Join(home, name)
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	message := func(id, model string, day int) string {
		return fmt.Sprintf(`{"type":"assistant","timestamp":%q,"message":{"id":%q,"model":%q,"usage":{"input_tokens":10,"output_tokens":2,"cache_creation_input_tokens":3,"cache_read_input_tokens":100}}}`+"\n",
			now.AddDate(0, 0, day).Format(time.RFC3339), id, model)
	}
	msg := message("today", "chatgpt/gpt-6.2-sol", 0)
	write(".claude/projects/p/local.jsonl", msg+msg+
		message("oldest", "chatgpt/gpt-6.3-astra", -6)+message("expired", "chatgpt/gpt-6.2-sol", -7)+
		message("claude", "claude-opus-5-5", 0)+message("credit", "openrouter/openai/gpt-6.2-sol", -1))
	write(".claude/projects/p/synced.jsonl", message("elsewhere", "chatgpt/gpt-6.2-sol", 0))
	write(".local/state/claude-history/others", "synced\n")

	days, _, _, plans := countTokens(now)
	if plans["chatgpt"] != (planTokens{today: 15, week: 30}) || plans["openrouter"] != (planTokens{week: 15}) ||
		plans["claude"] != (planTokens{today: 15, week: 15}) || days[6].Tokens != 30 {
		t.Fatalf("plans: %+v; days: %+v", plans, days)
	}
}

func TestAnswered(t *testing.T) {
	parse := func(s string) transcript { return parseTranscript(bufio.NewReader(strings.NewReader(s))) }
	landed := `{"type":"assistant","uuid":"a0","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"Hi."}]}}
{"type":"user","uuid":"u1","message":{"content":"next"}}
`
	if tr := parse(landed); tr.midTurn || !tr.unanswered {
		t.Errorf("a reply that just landed should be unanswered: %+v", tr)
	}
	if tr := parse(landed + `{"type":"assistant","uuid":"a1","message":{"stop_reason":"tool_use","content":[{"type":"tool_use","name":"Bash","input":{}}]}}
`); tr.unanswered {
		t.Errorf("Claude started on it: %+v", tr)
	}
	if tr := parse(landed + `{"type":"user","uuid":"u2","message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}}
`); tr.unanswered {
		t.Errorf("an interrupted turn is over: %+v", tr)
	}
	if tr := parse(landed + `{"type":"assistant","uuid":"a1","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"Done."}]}}
{"type":"user","uuid":"c1","isCompactSummary":true,"message":{"content":"This session is being continued... CED-2482, PR #1014"}}
`); tr.unanswered || len(tr.messages) != 3 || len(tr.refs) != 0 {
		t.Errorf("a compaction summary isn't your message: %+v", tr)
	}
	if tr := parse(`{"type":"user","uuid":"u1","message":{"content":"<command-name>/model</command-name>"}}
{"type":"user","uuid":"u2","message":{"content":"<leader>aa should open a new chat"}}
`); len(tr.messages) != 1 || tr.messages[0].Text != "<leader>aa should open a new chat" {
		t.Errorf("yours may start with <, Claude Code's tags aren't yours: %+v", tr.messages)
	}

	now := time.Now()
	cases := []struct {
		name string
		t    transcript
		want bool
	}{
		{"answered", transcript{mod: now}, true},
		{"just landed", transcript{unanswered: true, mod: now}, false},
		{"mid turn", transcript{midTurn: true, mod: now}, false},
		{"never answered", transcript{unanswered: true, mod: now.Add(-3 * time.Minute)}, true},
	}
	for _, c := range cases {
		if got := answered(c.t, now); got != c.want {
			t.Errorf("%s: answered = %v, want %v", c.name, got, c.want)
		}
	}
}

func TestSummaryLines(t *testing.T) {
	agents := []Agent{
		{ID: "a", Title: "Fix the flake", Status: "working", Activity: "Running tests", Done: 2, Total: 4, Queued: []string{"x", "y"}},
		{ID: "b", Title: "Tidy tmux", Status: "waiting", Activity: "Allow Bash?"},
		{ID: "c", Title: "Ship it", Status: "idle"},
		{ID: "d", Title: "Old", Status: "idle"},
	}
	s := summarize(agents, map[string]string{"c": "Ship it"})
	got := []string{}
	for _, l := range s.Sessions {
		got = append(got, l.Title+":"+l.Status)
	}
	if fmt.Sprint(got) != "[Tidy tmux:waiting Fix the flake:working Ship it:done]" || s.Queued != 2 || s.Sessions[1].Queued != 2 {
		t.Fatalf("lines %v queued %d", got, s.Queued)
	}
}

func TestModelName(t *testing.T) {
	for id, want := range map[string]string{"claude-opus-5-5": "Opus 5.5", "claude-haiku-4-5-20251001": "Haiku 4.5", "claude-fable-5-2": "Fable 5.2"} {
		if got := modelName(id); got != want {
			t.Errorf("%s: %q, want %q", id, got, want)
		}
	}
}

func TestTurnSteps(t *testing.T) {
	msgs := []Message{{ID: "1", Role: "user", Text: "old"}, {ID: "2", Role: "tool", Text: "Bash: old"}, {ID: "3", Role: "user", Text: "go"},
		{ID: "4", Role: "tool", Text: "Read: a"}, {ID: "5", Role: "assistant", Text: "hm"}, {ID: "6", Role: "tool", Text: "Edit: b"}}
	if got := turnSteps(msgs); fmt.Sprint(got) != "[Read: a Edit: b]" {
		t.Fatalf("steps %v", got)
	}
}

func TestShareSteps(t *testing.T) {
	got := shareSteps([][]string{{"a1", "a2", "a3", "a4"}, nil, {"c1", "c2"}, {"d1"}}, 5)
	if fmt.Sprint(got) != "[[a3 a4] [] [c1 c2] [d1]]" {
		t.Fatalf("steps %v", got)
	}
}

// A turn that ended on a question needs you: on the activity as waiting, with the question,
// and counted once (not also as finished).
func TestAskingNeedsYou(t *testing.T) {
	agents := []Agent{{ID: "a", Title: "Ship it", Status: "idle", Asks: "Push to main?"}, {ID: "b", Status: "idle"}}
	s := summarize(agents, map[string]string{"a": "Ship it", "b": "Other"})
	if s.Waiting != 1 || s.asking != 1 || s.Finished != 1 || s.Title != "Ship it" || s.Step != "Push to main?" {
		t.Fatalf("summary: %+v", s)
	}
	if l := s.Sessions[0]; l.Status != "waiting" || l.Step != "Push to main?" || l.Steps != nil {
		t.Fatalf("row: %+v", l)
	}
	if agents[0].Status != "idle" {
		t.Fatalf("summarize changed the caller's agents")
	}
}

// A background command runs from its launch until Claude Code says it ended; a foreground
// agent's result isn't a launch.
func TestBackgroundTasks(t *testing.T) {
	now := time.Now().UTC().Format(time.RFC3339)
	lines := []string{
		`{"type":"assistant","timestamp":"` + now + `","message":{"content":[{"type":"tool_use","id":"u1","name":"Bash","input":{"command":"until ...","description":"Wait for CI","run_in_background":true}},{"type":"tool_use","id":"u2","name":"Monitor","input":{"description":"Watch deploy","timeout_ms":600000}},{"type":"tool_use","id":"u3","name":"Agent","input":{"description":"Look around","run_in_background":false}},{"type":"tool_use","id":"u4","name":"Bash","input":{"command":"make","description":"Build it","timeout":60000}},{"type":"tool_use","id":"u5","name":"Bash","input":{"command":"ls","description":"List files"}}]}}`,
		`{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"u1","content":"Command running in background with ID: b1. Output is being written to: /tmp/x"},{"type":"tool_result","tool_use_id":"u2","content":[{"type":"text","text":"Monitor started (task b2, expires in 10m unless re-armed)"}]},{"type":"tool_result","tool_use_id":"u3","content":"Found it. agentId: a9"},{"type":"tool_result","tool_use_id":"u4","content":"building...\nCommand did not complete within its 60s timeout and was moved to the background (ID: b4). Output is being written to: /tmp/x"},{"type":"tool_result","tool_use_id":"u5","content":"a b"}]}}`,
	}
	tr := parseTranscript(bufio.NewReader(strings.NewReader(strings.Join(lines, "\n") + "\n")))
	if got := tr.runningBackground(time.Now()); fmt.Sprint(got) != "[Wait for CI Watch deploy Build it]" {
		t.Fatalf("running %v", got)
	}
	if got := tr.runningBackground(time.Now().Add(20 * time.Minute)); fmt.Sprint(got) != "[Wait for CI Build it]" {
		t.Fatalf("after the monitor's timeout: %v", got)
	}
	lines = append(lines,
		`{"type":"attachment","attachment":{"type":"queued_command","prompt":"<task-notification>\n<task-id>b2</task-id>\n<summary>Monitor event: \"Watch deploy\"</summary>\n<event>ok</event>\n</task-notification>"}}`,
		`{"type":"attachment","attachment":{"type":"queued_command","prompt":"<task-notification>\n<task-id>b1</task-id>\n<tool-use-id>u1</tool-use-id>\n<status>completed</status>\n</task-notification>"}}`,
		`{"type":"attachment","attachment":{"type":"queued_command","prompt":"<task-notification>\n<task-id>b4</task-id>\n<status>completed</status>\n</task-notification>"}}`)
	tr = parseTranscript(bufio.NewReader(strings.NewReader(strings.Join(lines, "\n") + "\n")))
	if got := tr.runningBackground(time.Now()); fmt.Sprint(got) != "[Watch deploy]" {
		t.Fatalf("after b1 ended (a monitor event isn't an end): %v", got)
	}
}

// Idle but waiting on background tasks: its own row, after working ones, with the tasks as steps.
func TestSummaryBackground(t *testing.T) {
	agents := []Agent{
		{ID: "a", Title: "Ship it", Status: "idle", Background: []string{"Wait for CI", "Watch deploy"}},
		{ID: "b", Title: "Fix", Status: "working"},
	}
	s := summarize(agents, map[string]string{})
	if s.Background != 1 || len(s.Sessions) != 2 {
		t.Fatalf("summary %+v", s)
	}
	if l := s.Sessions[1]; l.Status != "background" || l.Step != "Watch deploy" || fmt.Sprint(l.Steps) != "[Wait for CI Watch deploy]" {
		t.Fatalf("row %+v", l)
	}
}

// A question's line is kept only where the app can put choices under it; "?" in code or a
// link alone doesn't send a message to the model; offers don't make a session need you.
func TestAsks(t *testing.T) {
	text := "Done.\n\n```\ncurl x?y=1\n```\n| a | b |\n---\n1. Push to main?\n2. I can also tag it if you'd like."
	got := tidyAsks(text, []Question{
		{Question: "In code", Line: 4, Options: []string{"a"}},
		{Question: "In a table", Line: 6}, {Question: "A rule", Line: 7}, {Question: "Past the end", Line: 40},
		{Question: " Push to main? ", Line: 8, Options: []string{"Yes", "No", "c", "d", "e"}},
		{Question: ""}, {Question: "Tag it?", Line: 9, Options: []string{"Yes", "No"}, Optional: true},
	})
	lines := []int{}
	for _, q := range got {
		lines = append(lines, q.Line)
	}
	if fmt.Sprint(lines) != "[0 0 0 0 8 9]" || len(got[0].Options) != 0 || len(got[4].Options) != 4 || got[4].Question != "Push to main?" {
		t.Errorf("tidied: %+v", got)
	}
	if needsYou(got[5:]) != "" || needsYou(got[4:]) != "Push to main?" {
		t.Error("only a question that isn't an offer needs you")
	}
	if mayAsk("Ran `curl x?y=1`, see https://a.b/c?d=1\n```\nwhich foo?\n```") || !mayAsk("Say if you want it.") || !mayAsk("Ship it?") {
		t.Error("mayAsk")
	}
	if n := numbered("a\nb"); n != "1| a\n2| b\n" {
		t.Errorf("numbered: %q", n)
	}
	if n := numbered(strings.Repeat("x", 30000) + "\n" + strings.Repeat("y", 30000) + "\nz"); !strings.HasPrefix(n, "2| y") {
		t.Errorf("a long message keeps its end and its numbers: %.10q", n)
	}
}

func TestUnpatch(t *testing.T) {
	before := "a\nb\nc\nd\ne\n"
	now := "a\nB\nc\nd\ne\nf\n"
	hunks := []hunk{
		{OldStart: 1, NewStart: 1, Lines: []string{" a", "-b", "+B", " c"}},
		{OldStart: 4, NewStart: 4, Lines: []string{" d", " e", "+f"}},
	}
	if got, err := unpatch(now, hunks); err != nil || got != before {
		t.Fatalf("unpatch = %q, %v", got, err)
	}
	// Lines added above since: found further down
	if got, err := unpatch("x\ny\n"+now, hunks); err != nil || got != "x\ny\n"+before {
		t.Fatalf("shifted unpatch = %q, %v", got, err)
	}
	if _, err := unpatch("nothing like it\n", hunks); err == nil {
		t.Fatal("unpatch of an unrelated file should fail")
	}
}

// A turn Claude Code ended on an API error (its own "<synthetic>" reply, stop_sequence) is
// over: replies go out (they were held as mid-turn for good), and the session is blocked on
// the plan that refused it until it switches to another plan's model.
func TestBlockedOnLimit(t *testing.T) {
	claude := `{"type":"user","message":{"content":"keep going"}}
{"type":"assistant","message":{"model":"claude-opus-5-5","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Bash","input":{"command":"ls"}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","content":"ok"}]}}
{"type":"assistant","uuid":"e1","timestamp":"2026-12-15T02:08:26Z","isApiErrorMessage":true,"error":"rate_limit","apiErrorStatus":429,"message":{"model":"<synthetic>","stop_reason":"stop_sequence","content":[{"type":"text","text":"API Error: Server is temporarily limiting requests (not your usage limit) · litellm.RateLimitError\n\nLiteLLM: model group 'claude-opus-5-5' failed with the error above."}]}}
`
	tr := parseTranscript(bufio.NewReader(strings.NewReader(claude)))
	if tr.midTurn || !answered(tr, time.Now()) {
		t.Fatalf("an API error left the turn open: replies would be held")
	}
	if tr.apiErr == nil || tr.apiErr.kind != "limit" || tr.apiErr.model != "claude-opus-5-5" || tr.apiErr.id != "e1/0" {
		t.Fatalf("apiErr %+v", tr.apiErr)
	}
	if last := tr.messages[len(tr.messages)-1]; last.Role != "error" {
		t.Fatalf("the error shows as %q", last.Role)
	}
	if tr.model != "Opus 5.5" {
		t.Fatalf("model %q: the synthetic reply took its place", tr.model)
	}
	if b := blockedFor("s", "claude-opus-5-5", tr, time.Now()); b == nil || b.Plan != "claude" {
		t.Fatalf("not blocked: %+v", b)
	}
	if b := blockedFor("s", "chatgpt/gpt-6.3-astra", tr, time.Now()); b != nil {
		t.Fatalf("switched to ChatGPT, still blocked: %+v", b)
	}

	chatgpt := `{"type":"assistant","uuid":"e2","timestamp":"2026-12-15T02:08:26Z","isApiErrorMessage":true,"error":"server_error","apiErrorStatus":502,"message":{"model":"<synthetic>","stop_reason":"stop_sequence","content":[{"type":"text","text":"API Error: 502 ... \"code\":\"subscription_sharing_usage_limit_exceeded\"}}\n\nLiteLLM: model group 'chatgpt/gpt-6.3-astra' failed"}]}}
`
	tr = parseTranscript(bufio.NewReader(strings.NewReader(chatgpt)))
	b := blockedFor("s", "chatgpt/gpt-6.3-astra", tr, time.Now())
	if b == nil || b.Plan != "chatgpt" || b.ResetsAt != 0 || b.AutoResume || b.locked(time.Now()) {
		t.Fatalf("ChatGPT: %+v", b)
	}

	// A reply that gets through, or a message from you, ends the block
	tr = parseTranscript(bufio.NewReader(strings.NewReader(claude + `{"type":"user","message":{"content":"Continue."}}
`)))
	if tr.apiErr != nil {
		t.Fatalf("still blocked after your message")
	}
	// Other errors (a bad request, auth) don't block
	tr = parseTranscript(bufio.NewReader(strings.NewReader(`{"type":"assistant","uuid":"e3","isApiErrorMessage":true,"error":"unknown","apiErrorStatus":400,"message":{"model":"<synthetic>","stop_reason":"stop_sequence","content":[{"type":"text","text":"API Error: 400 no healthy deployments"}]}}
`)))
	if blockedFor("s", "", tr, time.Now()) != nil || tr.midTurn {
		t.Fatalf("a 400 blocked it, or left the turn open")
	}
}

// Claude's 5-hour limit, read from the plan's limits: the session waits until it resets.
func TestBlockedUntilReset(t *testing.T) {
	now := time.Now()
	usageCache.Lock()
	usageCache.limits, usageCache.at, usageCache.tried = []UsageLimit{
		{"5-hour", 100, "critical", now.Add(30 * time.Minute)},
		{"Week", 20, "normal", now.Add(5 * 24 * time.Hour)},
		{"Week · Fable", 100, "critical", now.Add(2 * 24 * time.Hour)},
	}, now, now
	usageCache.Unlock()
	resumes = &resumeState{loaded: true, Off: map[string]bool{"off": true}, Armed: map[string]string{}, Done: map[string]bool{}}
	tr := transcript{apiErr: &apiError{id: "e", kind: "limit", model: "claude-opus-5-5", at: now.Add(-time.Minute)}}
	b := blockedFor("s", "claude-opus-5-5", tr, now)
	if b == nil || b.Window != "5-hour" || b.ResetsAt != now.Add(30*time.Minute).Unix() || !b.AutoResume || !b.locked(now) {
		t.Fatalf("Opus: %+v", b)
	}
	// Fable's own weekly limit is full too: it waits for that one
	tr.apiErr.model = "claude-fable-5-2"
	if b = blockedFor("s", "claude-fable-5-2", tr, now); b.Window != "Week · Fable" || b.Message != "Claude's weekly Fable limit" {
		t.Fatalf("Fable: %+v", b)
	}
	if b = blockedFor("off", "claude-fable-5-2", tr, now); b.AutoResume {
		t.Fatalf("auto-resume was turned off")
	}
	// No full limit (the provider limiting requests): a short wait
	usageCache.Lock()
	usageCache.limits = []UsageLimit{{"5-hour", 40, "normal", now.Add(time.Hour)}}
	usageCache.Unlock()
	if b = blockedFor("s", "claude-opus-5-5", tr, now); b.Window != "" || b.ResetsAt != tr.apiErr.at.Add(transientWait).Unix() {
		t.Fatalf("transient: %+v", b)
	}
}
