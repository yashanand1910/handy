package main

import (
	"bufio"
	"encoding/json"
	"os"
	"os/exec"
	"strings"
	"testing"
)

// Your messages come back out of their thread's tag; an answer or ask tool call goes in its
// thread, not the steps; a turn you started that ends with no answer has its last note as one.
func TestThreads(t *testing.T) {
	msg := func(s string) string { b, _ := json.Marshal(wrapThread("ab12", s)); return string(b) }
	jsonl := `{"type":"user","uuid":"u1","message":{"content":` + msg("fix the flake") + `}}
{"type":"assistant","uuid":"a1","message":{"stop_reason":"tool_use","content":[{"type":"text","text":"Looking."},{"type":"tool_use","name":"Bash","input":{"command":"go test"}}]}}
{"type":"user","uuid":"r1","message":{"content":[{"type":"tool_result","content":"ok"}]}}
{"type":"assistant","uuid":"a2","message":{"stop_reason":"tool_use","content":[{"type":"tool_use","name":"mcp__handy__ask","input":{"thread":"ab12","questions":[{"question":"Push to main?","options":["Yes","No"]}]}}]}}
{"type":"user","uuid":"r2","message":{"content":[{"type":"tool_result","content":"Asked."}]}}
{"type":"assistant","uuid":"a3","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"Waiting."}]}}
`
	tr := parseTranscript(bufio.NewReader(strings.NewReader(jsonl)))
	got := threadMessages(tr.messages, "ab12")
	if len(got) != 2 || got[0].Text != "fix the flake" || got[1].Kind != "ask" || got[1].Questions[0].Question != "Push to main?" {
		t.Fatalf("thread %+v", got)
	}
	if tr.prompt != "fix the flake" || openAsk(tr.messages) != "Push to main?" {
		t.Fatalf("prompt %q ask %q", tr.prompt, openAsk(tr.messages))
	}
	for _, m := range tr.messages {
		if m.Role == "tool" && strings.Contains(m.Text, "handy") {
			t.Fatal("an ask isn't a step")
		}
	}

	// Answered in the thread: no longer waiting. A turn with no answer: its last note is one.
	jsonl += `{"type":"user","uuid":"u2","message":{"content":` + msg("Yes") + `}}
{"type":"assistant","uuid":"a4","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"Pushed."}]}}
`
	tr = parseTranscript(bufio.NewReader(strings.NewReader(jsonl)))
	got = threadMessages(tr.messages, "ab12")
	if openAsk(tr.messages) != "" || len(got) != 4 || got[3].Text != "Pushed." || got[3].Kind != "answer" {
		t.Fatalf("thread %+v", got)
	}
	if l := threadList("none", tr.messages); len(l) != 1 || l[0].Title != "fix the flake" || l[0].Count != 4 || l[0].Kind != "answer" {
		t.Fatalf("list %+v", l)
	}

	// A turn a background task started, with no answer: its notes stay notes
	jsonl += `{"type":"user","uuid":"u3","message":{"content":"<task-notification>done</task-notification>"}}
{"type":"assistant","uuid":"a5","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"CI passed."}]}}
`
	tr = parseTranscript(bufio.NewReader(strings.NewReader(jsonl)))
	if n := len(threadMessages(tr.messages, "ab12")); n != 4 {
		t.Fatalf("a woken turn's note went in the thread: %d", n)
	}
}

// The handy MCP server answers claude's handshake and tool calls.
func TestMCP(t *testing.T) {
	if os.Getenv("AGENTD_MCP") == "1" {
		runMCP()
		return
	}
	cmd := exec.Command(os.Args[0], "-test.run=TestMCP")
	cmd.Env = append(os.Environ(), "AGENTD_MCP=1")
	cmd.Stdin = strings.NewReader(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/list"}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"answer","arguments":{"thread":"ab12","text":"Done."}}}
{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"answer","arguments":{"text":"Done."}}}
`)
	out, err := cmd.Output()
	if err != nil {
		t.Fatal(err)
	}
	s := string(out)
	for _, want := range []string{`"protocolVersion":"2025-06-18"`, `"name":"ask"`, `"isError":false`, `"isError":true`} {
		if !strings.Contains(s, want) {
			t.Fatalf("missing %s in %s", want, s)
		}
	}
	if strings.Count(s, `"jsonrpc"`) != 4 {
		t.Fatalf("a notification got an answer: %s", s)
	}
}
