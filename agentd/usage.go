package main

import (
	"bufio"
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Usage is this machine's Claude usage for the app's summary card: the plan limits of the
// account it's logged into (the same on every machine using that account), and the tokens
// its own sessions used.
type Usage struct {
	Account  string       `json:"account"`  // account id, so the app can group machines
	Email    string       `json:"email"`    // shown when machines use different accounts
	Limits   []UsageLimit `json:"limits"`   // empty when they can't be read (logged out, offline)
	LimitsAt time.Time    `json:"limitsAt"` // when the limits were fetched
	Days     []UsageDay   `json:"days"`     // the last 7 days, oldest first (UTC)
	Models   []UsageCount `json:"models"`   // this week, most first
	Projects []UsageCount `json:"projects"` // this week, most first
	// Plans: what the other plans have left, beside Claude's limits (ChatGPT, OpenRouter)
	Plans []PlanUsage `json:"plans"`
}

// PlanUsage is one other plan's state. Neither has Claude's percent limits: ChatGPT reports
// only that a limit was hit, and OpenRouter is prepaid credit.
type PlanUsage struct {
	Plan    string     `json:"plan"`              // chatgpt | openrouter
	Name    string     `json:"name"`              // "ChatGPT", "OpenRouter"
	Tokens  int        `json:"tokens"`            // last 7 days (UTC), by this machine's sessions
	Today   int        `json:"today"`             // today's tokens (UTC)
	Limited *time.Time `json:"limited,omitempty"` // ChatGPT: a request hit a usage limit at this time
	Balance *float64   `json:"balance,omitempty"` // OpenRouter: dollars of credit left
	Credits float64    `json:"credits,omitempty"` // OpenRouter: dollars bought
	Spent   float64    `json:"spent,omitempty"`   // OpenRouter: dollars this week (the whole account)
	Manage  string     `json:"manage"`            // where to see or change it
}

// UsageLimit is one of the plan's limits, as Claude Code's /usage shows them.
type UsageLimit struct {
	Label    string    `json:"label"`    // "5-hour", "Week", "Week · Fable"
	Percent  float64   `json:"percent"`  // used
	Severity string    `json:"severity"` // normal | warning | critical
	ResetsAt time.Time `json:"resetsAt"`
}

type UsageDay struct {
	Date   string `json:"date"` // 2026-12-04
	Tokens int    `json:"tokens"`
}

type UsageCount struct {
	Name   string `json:"name"`
	Tokens int    `json:"tokens"`
}

var limitsFile = filepath.Join(home, ".local/state/agentd/usage.json")

const limitsEvery = 5 * time.Minute

var usageCache struct {
	sync.Mutex
	limits []UsageLimit
	at     time.Time            // last successful fetch
	tried  time.Time            // last attempt: a failure keeps the old limits and waits too
	files  map[string]fileUsage // per transcript, recounted only when it changes
}

// fileUsage is one transcript's tokens: by day, and by model, plus its project.
type fileUsage struct {
	mod     time.Time
	size    int64
	offset  int64           // bytes counted so far: a growing transcript costs only its new lines
	counted map[string]bool // a reply is written as several lines with the same message id
	project string
	days    map[string]int
	models  map[string]map[string]int // day -> model -> tokens
	plans   map[string]map[string]int // day -> plan (claude, chatgpt, openrouter) -> tokens
}

func (d *daemon) handleUsage(w http.ResponseWriter, r *http.Request) {
	u := Usage{}
	a := claudeAccount()
	u.Account, u.Email = a.UUID, a.Email

	usageCache.Lock()
	loadLimits()
	// The endpoint rate-limits after a handful of calls (a 429 for ~5 minutes), so ask at
	// most every few minutes, whether the last try worked or not; limits move slowly.
	// A reset that has passed since the last read makes those numbers wrong at once: read
	// again, but no more than once a minute.
	reset := false
	for _, l := range usageCache.limits {
		reset = reset || (l.ResetsAt.After(usageCache.at) && !l.ResetsAt.After(time.Now()))
	}
	if reset && time.Since(usageCache.tried) > time.Minute ||
		time.Since(usageCache.tried) > limitsEvery && time.Since(usageCache.at) > limitsEvery {
		usageCache.tried = time.Now()
		if l, err := fetchLimits(); err == nil {
			saveLimits(l)
		}
	}
	u.Limits, u.LimitsAt = usageCache.limits, usageCache.at
	if u.Limits == nil {
		u.Limits = []UsageLimit{}
	}
	var tokens map[string]planTokens
	u.Days, u.Models, u.Projects, tokens = countTokens(time.Now())
	usageCache.Unlock()
	u.Plans = otherPlans(tokens) // may ask OpenRouter: not while holding the cache
	writeJSON(w, u)
}

// loadLimits reads the last limits after a restart, until a fetch works. Call with usageCache held.
func loadLimits() {
	if usageCache.limits != nil {
		return
	}
	var saved struct {
		Limits []UsageLimit
		At     time.Time
	}
	if b, err := os.ReadFile(limitsFile); err == nil && json.Unmarshal(b, &saved) == nil {
		usageCache.limits, usageCache.at = saved.Limits, saved.At
	}
}

// saveLimits keeps fresh limits, in memory and on disk. Call with usageCache held.
func saveLimits(l []UsageLimit) {
	usageCache.limits, usageCache.at = l, time.Now()
	b, _ := json.Marshal(map[string]any{"limits": l, "at": usageCache.at})
	os.WriteFile(limitsFile, b, 0o600)
}

// claudeLimits is the plan's limits as last read. Older than after (a session was just
// refused), they're read again in the background, at most once a minute: the endpoint
// rate-limits.
func claudeLimits(after time.Time) []UsageLimit {
	usageCache.Lock()
	defer usageCache.Unlock()
	loadLimits()
	if usageCache.at.Before(after) && time.Since(usageCache.tried) > time.Minute {
		usageCache.tried = time.Now()
		go func() {
			l, err := fetchLimits()
			if err != nil {
				return
			}
			usageCache.Lock()
			saveLimits(l)
			usageCache.Unlock()
			scanCache.expire()
		}()
	}
	return usageCache.limits
}

// fullLimit is the Claude limit that's used up for a model, if one is: of those that apply
// to it (5-hour, week, and the model's own week), the one that frees up last. Reset already:
// not full, whatever it said. refused: when the model refused, so limits read before are read again.
func fullLimit(model string, refused, now time.Time) (UsageLimit, bool) {
	var full UsageLimit
	found := false
	for _, l := range claudeLimits(refused) {
		if l.Percent < 99.5 || !l.ResetsAt.After(now) {
			continue
		}
		if _, only, scoped := strings.Cut(l.Label, " · "); scoped && !strings.Contains(strings.ToLower(model), strings.ToLower(only)) {
			continue
		}
		if !found || l.ResetsAt.After(full.ResetsAt) {
			full, found = l, true
		}
	}
	return full, found
}

// Account is the Claude account a machine uses: Claude Code's own record after /login, else
// accountFile, which a spawn copies from the spawning machine for a machine that only has
// CLAUDE_CODE_OAUTH_TOKEN (the token can't read its own account).
type Account struct {
	UUID  string `json:"accountUuid"`
	Email string `json:"emailAddress"`
}

var accountFile = filepath.Join(home, ".config/agentd/account.json")

func claudeAccount() Account {
	var c struct {
		OAuth Account `json:"oauthAccount"`
	}
	if b, err := os.ReadFile(filepath.Join(home, ".claude.json")); err == nil {
		json.Unmarshal(b, &c)
	}
	if c.OAuth.UUID == "" {
		if b, err := os.ReadFile(accountFile); err == nil {
			json.Unmarshal(b, &c.OAuth)
		}
	}
	return c.OAuth
}

// fetchLimits asks Anthropic for the plan's limits with this machine's Claude Code login,
// the same read-only request Claude Code's /usage makes. Without a /login (only a
// `claude setup-token` token, which can't read them: 403) they come from the rate-limit
// headers of a one-token reply instead.
func fetchLimits() ([]UsageLimit, error) {
	var creds struct {
		OAuth struct {
			Token string `json:"accessToken"`
		} `json:"claudeAiOauth"`
	}
	b, _ := os.ReadFile(filepath.Join(home, ".claude/.credentials.json"))
	if json.Unmarshal(b, &creds); creds.OAuth.Token == "" {
		return tokenLimits()
	}
	req, _ := http.NewRequest("GET", "https://api.anthropic.com/api/oauth/usage", nil)
	req.Header.Set("Authorization", "Bearer "+creds.OAuth.Token)
	req.Header.Set("anthropic-beta", "oauth-2025-04-20")
	resp, err := (&http.Client{Timeout: 10 * time.Second}).Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusForbidden {
		return tokenLimits()
	}
	if resp.StatusCode != http.StatusOK { // e.g. 429: its error body would decode as no limits
		return nil, fmt.Errorf("usage: %s", resp.Status)
	}
	var body struct {
		Limits []struct {
			Kind     string    `json:"kind"`
			Percent  float64   `json:"percent_precise"`
			Severity string    `json:"severity"`
			ResetsAt time.Time `json:"resets_at"`
			Scope    *struct {
				Model *struct {
					Name string `json:"display_name"`
				} `json:"model"`
			} `json:"scope"`
		} `json:"limits"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&body); err != nil {
		return nil, err
	}
	limits := []UsageLimit{}
	for _, l := range body.Limits {
		label := map[string]string{"session": "5-hour", "weekly_all": "Week"}[l.Kind]
		if l.Scope != nil && l.Scope.Model != nil && l.Scope.Model.Name != "" {
			label = "Week · " + l.Scope.Model.Name
		}
		if label == "" {
			label = strings.ReplaceAll(l.Kind, "_", " ")
		}
		limits = append(limits, UsageLimit{label, l.Percent, l.Severity, l.ResetsAt})
	}
	return limits, nil
}

// tokenLimits reads the limits from the headers Anthropic sends with every reply, asking for
// one token with CLAUDE_CODE_OAUTH_TOKEN. The 5-hour and weekly limits come with any model's
// reply; a model's own weekly limit (a third claim, "7d_oi" for Fable) only with its own, so
// it asks Fable.
func tokenLimits() ([]UsageLimit, error) {
	var token string
	for _, kv := range zshEnv("CLAUDE_CODE_OAUTH_TOKEN") {
		if v, ok := strings.CutPrefix(kv, "CLAUDE_CODE_OAUTH_TOKEN="); ok {
			token = v
		}
	}
	if token == "" {
		return nil, fmt.Errorf("no Claude login")
	}
	body := `{"model":"claude-fable-5-2","max_tokens":1,"system":"You are Claude Code, Anthropic's official CLI for Claude.","messages":[{"role":"user","content":"hi"}]}`
	req, _ := http.NewRequest("POST", "https://api.anthropic.com/v1/messages", strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("anthropic-version", "2023-06-01")
	req.Header.Set("anthropic-beta", "oauth-2025-04-20")
	req.Header.Set("content-type", "application/json")
	resp, err := (&http.Client{Timeout: 20 * time.Second}).Do(req)
	if err != nil {
		return nil, err
	}
	resp.Body.Close()
	limits := []UsageLimit{}
	claims := []struct{ key, label string }{{"5h", "5-hour"}, {"7d", "Week"}}
	for k := range resp.Header {
		if key, ok := strings.CutPrefix(strings.ToLower(k), "anthropic-ratelimit-unified-7d_"); ok {
			if key, ok = strings.CutSuffix(key, "-utilization"); ok {
				claims = append(claims, struct{ key, label string }{"7d_" + key, "Week · Fable"})
			}
		}
	}
	for _, l := range claims {
		h := func(k string) string { return resp.Header.Get("anthropic-ratelimit-unified-" + l.key + "-" + k) }
		used, err := strconv.ParseFloat(h("utilization"), 64)
		if err != nil {
			continue
		}
		reset, _ := strconv.ParseInt(h("reset"), 10, 64)
		severity := map[string]string{"allowed_warning": "warning", "rejected": "critical"}[h("status")]
		if severity == "" {
			severity = "normal"
		}
		limits = append(limits, UsageLimit{l.label, used * 100, severity, time.Unix(reset, 0).UTC()})
	}
	if len(limits) == 0 { // e.g. a 401: no headers
		return nil, fmt.Errorf("limits: %s", resp.Status)
	}
	return limits, nil
}

type planTokens struct{ today, week int }

// countTokens adds up the last 7 days of every transcript here (input, output and cache
// writes; cache reads are cheap re-reads and would drown the rest). Call with usageCache held.
func countTokens(now time.Time) (days []UsageDay, models, projects []UsageCount, plans map[string]planTokens) {
	if usageCache.files == nil {
		usageCache.files = map[string]fileUsage{}
	}
	now = now.UTC()
	since := now.AddDate(0, 0, -6).Truncate(24 * time.Hour)
	firstDay, today := since.Format("2006-01-02"), now.Format("2006-01-02")
	paths := transcriptFiles(filepath.Join(home, ".claude/projects/*/*.jsonl"))
	others := othersSessions()
	seen := map[string]bool{}
	for _, p := range paths {
		if others[strings.TrimSuffix(filepath.Base(p), ".jsonl")] {
			continue
		}
		st, err := os.Stat(p)
		if err != nil || st.ModTime().Before(since) {
			continue
		}
		seen[p] = true
		f, ok := usageCache.files[p]
		if ok && f.mod.Equal(st.ModTime()) && f.size == st.Size() {
			continue
		}
		if !ok || st.Size() < f.offset { // new, or rewritten: start over
			f = fileUsage{days: map[string]int{}, models: map[string]map[string]int{}, plans: map[string]map[string]int{}, counted: map[string]bool{}}
		}
		f.count(p)
		f.mod, f.size = st.ModTime(), st.Size()
		usageCache.files[p] = f
	}
	for p := range usageCache.files {
		if !seen[p] {
			delete(usageCache.files, p)
		}
	}

	byDay, byModel, byProject := map[string]int{}, map[string]int{}, map[string]int{}
	plans = map[string]planTokens{}
	for _, f := range usageCache.files {
		for day, m := range f.plans {
			if day < firstDay || day > today {
				continue
			}
			for p, n := range m {
				count := plans[p]
				count.week += n
				if day == today {
					count.today += n
				}
				plans[p] = count
			}
		}
		for day, n := range f.days {
			byDay[day] += n
			if day >= since.Format("2006-01-02") {
				byProject[cmp.Or(f.project, "other")] += n
			}
		}
		for day, m := range f.models {
			if day < since.Format("2006-01-02") {
				continue
			}
			for model, n := range m {
				byModel[model] += n
			}
		}
	}
	for i := 0; i < 7; i++ {
		day := since.AddDate(0, 0, i).Format("2006-01-02")
		days = append(days, UsageDay{day, byDay[day]})
	}
	return days, ranked(byModel), ranked(byProject), plans
}

// planOf is who pays for a model: its route in the gateway (gateway/config.yaml).
func planOf(model string) string {
	switch {
	case strings.HasPrefix(model, "chatgpt/"):
		return "chatgpt"
	case strings.HasPrefix(model, "openrouter/"):
		return "openrouter"
	}
	return "claude"
}

var openrouterUsage struct {
	sync.Mutex
	at                    time.Time
	credits, used, weekly float64
	ok                    bool
}

// otherPlans is ChatGPT's and OpenRouter's state, for the plans set up on this machine.
// OpenRouter is asked at most every five minutes.
func otherPlans(tokens map[string]planTokens) []PlanUsage {
	plans := []PlanUsage{}
	chatgpt.Lock()
	loadChatGPT()
	signedIn := chatgpt.creds.Refresh != ""
	chatgpt.Unlock()
	if count := tokens["chatgpt"]; signedIn || count.week > 0 {
		p := PlanUsage{Plan: "chatgpt", Name: "ChatGPT", Tokens: count.week, Today: count.today, Manage: "https://chatgpt.com/settings/usage"}
		if t := chatgptLimited(); !t.IsZero() {
			p.Limited = &t
		}
		plans = append(plans, p)
	}
	key := ""
	for _, kv := range zshEnv("OPENROUTER_API_KEY") {
		if v, ok := strings.CutPrefix(kv, "OPENROUTER_API_KEY="); ok {
			key = v
		}
	}
	if key == "" {
		return plans
	}
	o := &openrouterUsage
	o.Lock()
	defer o.Unlock()
	if time.Since(o.at) > 5*time.Minute {
		o.at = time.Now()
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		auth := map[string]string{"Authorization": "Bearer " + key}
		var credits struct {
			Data struct {
				Total float64 `json:"total_credits"`
				Used  float64 `json:"total_usage"`
			} `json:"data"`
		}
		var k struct {
			Data struct {
				Weekly float64 `json:"usage_weekly"`
			} `json:"data"`
		}
		if getJSON(ctx, "https://openrouter.ai/api/v1/credits", auth, &credits) == nil &&
			getJSON(ctx, "https://openrouter.ai/api/v1/key", auth, &k) == nil {
			o.credits, o.used, o.weekly, o.ok = credits.Data.Total, credits.Data.Used, k.Data.Weekly, true
		}
	}
	count := tokens["openrouter"]
	p := PlanUsage{Plan: "openrouter", Name: "OpenRouter", Tokens: count.week, Today: count.today,
		Manage: "https://openrouter.ai/settings/credits"}
	if o.ok {
		left := o.credits - o.used
		p.Balance, p.Credits, p.Spent = &left, o.credits, o.weekly
	}
	return append(plans, p)
}

// count adds the transcript's complete lines after f.offset.
func (f *fileUsage) count(path string) {
	file, err := os.Open(path)
	if err != nil {
		return
	}
	defer file.Close()
	file.Seek(f.offset, io.SeekStart)
	r := bufio.NewReaderSize(file, 1<<20)
	for {
		line, err := r.ReadBytes('\n')
		if err != nil {
			break // a partial last line waits for the rest
		}
		f.offset += int64(len(line))
		if !bytes.Contains(line, []byte(`"usage"`)) {
			continue
		}
		var e struct {
			Type      string    `json:"type"`
			Timestamp time.Time `json:"timestamp"`
			Cwd       string    `json:"cwd"`
			Message   struct {
				ID    string `json:"id"`
				Model string `json:"model"`
				Usage struct {
					Input       int `json:"input_tokens"`
					Output      int `json:"output_tokens"`
					CacheCreate int `json:"cache_creation_input_tokens"`
				} `json:"usage"`
			} `json:"message"`
		}
		if json.Unmarshal(line, &e) != nil || e.Type != "assistant" || e.Message.ID == "" || f.counted[e.Message.ID] {
			continue
		}
		f.counted[e.Message.ID] = true
		if f.project == "" && e.Cwd != "" {
			f.project = filepath.Base(e.Cwd)
		}
		n := e.Message.Usage.Input + e.Message.Usage.Output + e.Message.Usage.CacheCreate
		if n == 0 || e.Message.Model == "" || strings.HasPrefix(e.Message.Model, "<") {
			continue
		}
		day := e.Timestamp.UTC().Format("2006-01-02")
		f.days[day] += n
		if f.models[day] == nil {
			f.models[day] = map[string]int{}
		}
		f.models[day][modelName(e.Message.Model)] += n
		if f.plans[day] == nil {
			f.plans[day] = map[string]int{}
		}
		f.plans[day][planOf(e.Message.Model)] += n
	}
}

// modelName turns "claude-opus-5-5" into "Opus 5.5".
func modelName(id string) string {
	if !strings.HasPrefix(id, "claude-") { // another lab's: the catalog has its name
		catalog.Lock()
		defer catalog.Unlock()
		for _, m := range catalog.c.Models {
			if m.ID == id {
				return m.Name
			}
		}
		return id
	}
	parts := strings.Split(strings.TrimPrefix(id, "claude-"), "-")
	if len(parts) == 0 {
		return id
	}
	name := strings.ToUpper(parts[0][:1]) + parts[0][1:]
	var version []string
	for _, p := range parts[1:] {
		if len(p) <= 2 { // version digits, not a date stamp
			version = append(version, p)
		}
	}
	if len(version) > 0 {
		name += " " + strings.Join(version, ".")
	}
	return name
}

func ranked(m map[string]int) []UsageCount {
	out := []UsageCount{}
	for k, v := range m {
		if v > 0 {
			out = append(out, UsageCount{k, v})
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Tokens > out[j].Tokens })
	if len(out) > 8 {
		out = out[:8]
	}
	return out
}
