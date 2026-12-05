package main

import (
	"context"
	"encoding/json"
	"net/http"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"sync"
	"time"
)

// Asks are tap-to-answer choices for the session's last message, so the app can answer
// without typing. Empty when the message asks nothing (or the turn isn't over).
type Asks struct {
	Message   string     `json:"message"` // the message they answer; "" when there are none
	Questions []Question `json:"questions"`
}

type Question struct {
	Question string   `json:"question"`
	Options  []string `json:"options"`
	Multi    bool     `json:"multi"`
}

const asksPrompt = `You turn the last message of a coding assistant into tap-to-answer choices for its user, who is on a phone and wants to avoid typing.

Return questions only when the message asks the user to decide, confirm, choose or answer something. For each thing asked, give:
- question: the decision in at most 8 words, as a label ("Push to main?", "Which limits to show")
- options: 2 to 4 short answers (at most 6 words each) the user would plausibly give, taken from the message's own alternatives when it lists them (keep its letters or numbers, e.g. "A: never scroll"); for yes/no asks use "Yes" and "No" variants that say what happens
- multi: true only if several options can be chosen together

Keep the message's order. At most 4 questions. If the message asks nothing (a report, a summary, "tell me if it breaks"), return {"questions": []}. Never invent a question the message doesn't ask.`

const asksSchema = `{"type":"object","properties":{"questions":{"type":"array","items":{"type":"object","properties":{"question":{"type":"string"},"options":{"type":"array","items":{"type":"string"}},"multi":{"type":"boolean"}},"required":["question","options","multi"]}}},"required":["questions"]}`

// Only messages that look like they ask something go to the model.
var asking = regexp.MustCompile(`(?i)\?|\b(which|choose|pick|prefer|confirm|let me know|tell me|do you want|should i|ok to|your call|decide)\b`)

var asksCache struct {
	sync.Mutex
	byMessage map[string][]Question
	running   map[string]chan struct{} // one model call per message
}

// handleAsks returns choices for the session's last message, if the turn has ended on one
// from Claude. The first request for a message waits for the model (a few seconds); the
// answer is kept, so every later one is instant.
func (d *daemon) handleAsks(w http.ResponseWriter, r *http.Request) {
	t := readTranscript(r.PathValue("id"))
	none := Asks{Questions: []Question{}}
	var last *Message
	for i := len(t.messages) - 1; i >= 0; i-- {
		if t.messages[i].Role != "tool" {
			last = &t.messages[i]
			break
		}
	}
	if last == nil || last.Role != "assistant" || t.midTurn || !asking.MatchString(last.Text) {
		writeJSON(w, none)
		return
	}
	questions := asksFor(r.Context(), last.ID, last.Text)
	if len(questions) == 0 {
		writeJSON(w, none)
		return
	}
	writeJSON(w, Asks{Message: last.ID, Questions: questions})
}

func asksFor(ctx context.Context, id, text string) []Question {
	c := &asksCache
	c.Lock()
	if c.byMessage == nil {
		c.byMessage, c.running = map[string][]Question{}, map[string]chan struct{}{}
	}
	if q, ok := c.byMessage[id]; ok {
		c.Unlock()
		return q
	}
	done, running := c.running[id]
	if !running {
		done = make(chan struct{})
		c.running[id] = done
		go func() {
			q := extractAsks(text)
			c.Lock()
			if len(c.byMessage) > 200 { // old messages' answers aren't asked for again
				c.byMessage = map[string][]Question{}
			}
			c.byMessage[id] = q
			delete(c.running, id)
			c.Unlock()
			close(done)
		}()
	}
	c.Unlock()
	select {
	case <-done:
	case <-ctx.Done():
		return nil
	}
	c.Lock()
	defer c.Unlock()
	return c.byMessage[id]
}

// extractAsks asks a small, fast model (Haiku, through Claude Code's print mode) for the
// choices. It runs with no tools, no settings (so no hooks: it never shows up as a session)
// and nothing saved to disk. The message is data on stdin, never part of the instructions.
func extractAsks(text string) []Question {
	if r := []rune(text); len(r) > 6000 {
		text = string(r[len(r)-6000:]) // the ask is at the end
	}
	ctx, cancel := context.WithTimeout(context.Background(), 40*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, claudeBin(), "-p", "--model", "haiku", "--tools", "", "--setting-sources", "",
		"--no-session-persistence", "--system-prompt", asksPrompt, "--json-schema", asksSchema, "--output-format", "json")
	cmd.Dir = os.TempDir()
	cmd.Env = zshEnv("CLAUDE_CODE_OAUTH_TOKEN") // the long-lived login, where there's no other
	cmd.Stdin = strings.NewReader(text)
	out, err := cmd.Output()
	if err != nil {
		return nil
	}
	var res struct {
		Output struct {
			Questions []Question `json:"questions"`
		} `json:"structured_output"`
	}
	if json.Unmarshal(out, &res) != nil {
		return nil
	}
	questions := []Question{}
	for _, q := range res.Output.Questions {
		if len(q.Options) >= 2 && q.Question != "" && len(questions) < 4 {
			if len(q.Options) > 4 {
				q.Options = q.Options[:4]
			}
			questions = append(questions, q)
		}
	}
	return questions
}

func claudeBin() string {
	if p, err := exec.LookPath("claude"); err == nil {
		return p
	}
	return home + "/.local/bin/claude"
}
