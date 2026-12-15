package main

import (
	"context"
	"encoding/json"
	"log"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"
)

// Asks are tap-to-answer choices for the session's last message, so the app can answer
// without typing, each shown in the message right where it's asked. Empty when the message
// asks nothing (or the turn isn't over). A question with no options wants a typed answer (a
// code, a name): the app shows it without chips.
type Asks struct {
	Message   string     `json:"message"` // the message they answer; "" when there are none
	Questions []Question `json:"questions"`
}

type Question struct {
	Question string   `json:"question"`
	Options  []string `json:"options"`
	Multi    bool     `json:"multi"`
	// The line of the message's text that asks it (from 1), where the app puts its choices;
	// 0 when there's no line to put them under (they go after the message)
	Line int `json:"line"`
	// Only an offer made in passing ("I can also… if you'd like"): it gets choices, but the
	// session doesn't need you for it
	Optional bool `json:"optional"`
}

const asksPrompt = `You turn the last message of a coding assistant into tap-to-answer choices for its user, who is on a phone and wants to avoid typing. The message comes with its lines numbered ("12| text").

Read the whole message and find every place it asks the user for something: a question, a request to decide, confirm, choose or approve, a request for information or an action only the user can give ("paste the code", "tell me which machine"), and an offer of more work the user can take up ("Want me to…?", "I can also… if you'd like", "say if you want…"). Numbered or bulleted question lists count item by item. Include every one, in the message's order; never merge two into one and never skip one.

Each must be asked on a line you can point to. Never invent a question the message doesn't ask, and don't make one out of a report, a caveat, a rhetorical question the message answers itself, a step the message says it will ask about later, or an instruction for later ("tell me if it breaks", "if it isn't there, let me know").

For each, give:
- line: the number of the line holding the words that ask it. When the message lists this question's alternatives on the lines right after it, the last of those lines instead.
- question: the decision in at most 8 words, as a label ("Push to main?", "Which limits to show")
- options: 2 to 4 short answers (at most 6 words each) the user would plausibly give, taken from the message's own alternatives when it lists them (keep its letters or numbers, e.g. "A: never scroll"); for yes/no asks use "Yes" and "No" variants that say what happens. When the answer can't be predicted (a code, a name, a pasted text, an open "what do you think?"), give no options: the user types it.
- multi: true only if several options can be chosen together
- optional: true only for an offer made in passing, which the user can ignore ("I can also… if you'd like", "say if you want…", "whenever you want"). false for everything asked outright (a sentence ending in "?", "which do you want", "your go-ahead", "send me…") and for anything the assistant says it is waiting on or still needs.

If the message asks nothing, return {"questions": []}.`

const asksSchema = `{"type":"object","properties":{"questions":{"type":"array","items":{"type":"object","properties":{"line":{"type":"integer"},"question":{"type":"string"},"options":{"type":"array","items":{"type":"string"}},"multi":{"type":"boolean"},"optional":{"type":"boolean"}},"required":["line","question","options","multi","optional"]}}},"required":["questions"]}`

// Only messages that look like they ask something go to the model: a "?" or an asking phrase
// in its prose (not in its code or links, where "?" is everywhere).
var (
	asking   = regexp.MustCompile(`(?i)\?|\b(which|choose|pick|prefer|confirm|let me know|tell me|do you want|want me|should i|shall i|would you|ok to|your call|decide|paste|send me|give me|go-ahead|if you'd like|if you want|say if)\b`)
	notProse = regexp.MustCompile("(?s)```.*?```|~~~.*?~~~|`[^`\n]*`|https?://\\S+")
)

func mayAsk(text string) bool { return asking.MatchString(notProse.ReplaceAllString(text, " ")) }

// needsYou is what the message waits on you for: its first question that isn't only an offer.
func needsYou(questions []Question) string {
	for _, q := range questions {
		if !q.Optional {
			return q.Question
		}
	}
	return ""
}

// asked is one message's choices, kept on disk: restarting agentd (every update does)
// doesn't ask the model about the day's messages again.
type asked struct {
	Questions []Question `json:"questions"`
	At        time.Time  `json:"at"`
}

var asksFile = filepath.Join(home, ".local/state/agentd/asks.json")

var asksCache struct {
	sync.Mutex
	byMessage map[string]asked
	running   map[string]chan struct{} // one model call per message
	failed    map[string]time.Time     // when the model last couldn't be asked
	tries     map[string]int           // and how often
}

// Model calls at a time: a restart with nothing kept would otherwise start one per session.
var asksSlots = make(chan struct{}, 3)

// handleAsks returns choices for the session's last message, if the turn has ended on one
// from Claude. The first request for a message waits for the model (a few seconds, usually
// already asked when the turn ended); the answer is kept, so every later one is instant.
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
	if last == nil || last.Role != "assistant" || t.midTurn || !mayAsk(last.Text) {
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
		c.byMessage, c.running, c.failed, c.tries = map[string]asked{}, map[string]chan struct{}{}, map[string]time.Time{}, map[string]int{}
		json.Unmarshal([]byte(readFile(asksFile)), &c.byMessage)
	}
	if a, ok := c.byMessage[id]; ok {
		c.Unlock()
		return a.Questions
	}
	done, running := c.running[id]
	// A model that can't be asked (no login, a rate limit) isn't asked again on every look:
	// a minute later, then two... then every 10 minutes. Never given up on: a limit that
	// resets brings the choices back (they went for good after 3 tries, so a question asked
	// while Claude's limit was used up never needed you)
	if n := c.tries[id]; !running && n > 0 && time.Since(c.failed[id]) < time.Duration(min(n, 10))*time.Minute {
		c.Unlock()
		return nil
	}
	if !running {
		done = make(chan struct{})
		c.running[id] = done
		go func() {
			asksSlots <- struct{}{}
			q, ok := extractAsks(text)
			if !ok { // once more: a failure would otherwise hide the choices from the chat that waits for them
				q, ok = extractAsks(text)
			}
			<-asksSlots
			c.Lock()
			if ok {
				c.byMessage[id] = asked{q, time.Now()}
				delete(c.tries, id)
				delete(c.failed, id)
				saveAsks()
			} else {
				c.tries[id]++
				c.failed[id] = time.Now()
			}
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
	return c.byMessage[id].Questions
}

// saveAsks writes the kept choices, the newest 300 messages' (older ones aren't asked for
// again: a session needs you for a day at most). Call with asksCache held.
func saveAsks() {
	c := &asksCache
	if len(c.byMessage) > 400 {
		ids := make([]string, 0, len(c.byMessage))
		for id := range c.byMessage {
			ids = append(ids, id)
		}
		sort.Slice(ids, func(i, j int) bool { return c.byMessage[ids[i]].At.After(c.byMessage[ids[j]].At) })
		for _, id := range ids[300:] {
			delete(c.byMessage, id)
		}
	}
	b, _ := json.Marshal(c.byMessage)
	tmp := asksFile + ".tmp"
	if os.WriteFile(tmp, b, 0o600) == nil {
		os.Rename(tmp, asksFile)
	}
}

// numbered is the message as the model reads it: each line after its number ("12| text"),
// so it can say where a question is asked. A very long message loses its start, not its
// numbers: the asks are at the end.
func numbered(text string) string {
	lines := strings.Split(text, "\n")
	from, size := len(lines), 0
	for from > 0 && size+len(lines[from-1]) < 40000 {
		from--
		size += len(lines[from]) + 8
	}
	var b strings.Builder
	for i := from; i < len(lines); i++ {
		b.WriteString(strconv.Itoa(i + 1))
		b.WriteString("| ")
		b.WriteString(lines[i])
		b.WriteByte('\n')
	}
	return b.String()
}

// tidyAsks makes the model's answer safe to show: at most 12 questions, 2 to 4 options each
// (fewer than 2 means typed, not picked), and a line only where the app can put choices under
// it: a line of prose, not one in a code block or a table, or a rule.
func tidyAsks(text string, raw []Question) []Question {
	lines := strings.Split(text, "\n")
	prose := make([]bool, len(lines))
	fenced := false
	for i, l := range lines {
		s := strings.TrimSpace(l)
		if strings.HasPrefix(s, "```") || strings.HasPrefix(s, "~~~") {
			fenced = !fenced
			continue
		}
		prose[i] = !fenced && !strings.HasPrefix(s, "|") && strings.ContainsFunc(s, func(r rune) bool { return unicode.IsLetter(r) || unicode.IsDigit(r) })
	}
	questions := []Question{}
	for _, q := range raw {
		if q.Question = strings.TrimSpace(q.Question); q.Question == "" || len(questions) == 12 {
			continue
		}
		switch {
		case len(q.Options) < 2:
			q.Options, q.Multi = []string{}, false
		case len(q.Options) > 4:
			q.Options = q.Options[:4]
		}
		if q.Line < 1 || q.Line > len(lines) || !prose[q.Line-1] {
			q.Line = 0
		}
		questions = append(questions, q)
	}
	return questions
}

// extractAsks asks a small, fast model (quickModels: Haiku, else a cheap one on OpenRouter)
// for the choices. It runs with no tools, no settings (so no hooks: it never shows up as a
// session) and nothing saved to disk. The message is data on stdin, never part of the
// instructions. ok is false when no model could be asked.
func extractAsks(text string) (questions []Question, ok bool) {
	for _, model := range quickModels() {
		if q, ok := extractWith(model, text); ok {
			return q, true
		}
	}
	return nil, false
}

func extractWith(model, text string) ([]Question, bool) {
	ctx, cancel := context.WithTimeout(context.Background(), 40*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, claudeBin(), "-p", "--model", model, "--tools", "", "--setting-sources", "",
		"--no-session-persistence", "--system-prompt", asksPrompt, "--json-schema", asksSchema, "--output-format", "json")
	cmd.Dir = os.TempDir()
	cmd.Env = zshEnv("CLAUDE_CODE_OAUTH_TOKEN") // the long-lived login, where there's no other
	if model != "haiku" {
		cmd.Env = append(cmd.Env, gatewayEnv()...) // another lab's model: through the gateway
	}
	cmd.Stdin = strings.NewReader(numbered(text))
	out, err := cmd.Output() // a failure still prints its JSON, with the reason
	var res struct {
		IsError bool   `json:"is_error"`
		Result  string `json:"result"`
		Output  *struct {
			Questions []Question `json:"questions"`
		} `json:"structured_output"`
	}
	if jerr := json.Unmarshal(out, &res); jerr != nil || res.IsError || res.Output == nil { // no answer isn't "asks nothing"
		log.Printf("asks: %s: %v %s", model, err, firstLine(res.Result))
		return nil, false
	}
	return tidyAsks(text, res.Output.Questions), true
}

func claudeBin() string {
	if p, err := exec.LookPath("claude"); err == nil {
		return p
	}
	return home + "/.local/bin/claude"
}
