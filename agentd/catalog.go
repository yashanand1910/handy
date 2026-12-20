package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"math"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"
)

// The model catalog: every model a session can run through the gateway (Claude on its
// plan, every other lab through OpenRouter), with public benchmark scores. Refreshed every
// 6 hours; a new model that ranks near the top is announced (GET /catalog in README).

// Bench is one score the app can rank and compare by.
type Bench struct {
	Key    string `json:"key"`
	Name   string `json:"name"`
	Detail string `json:"detail"`
	Source string `json:"source"`
	URL    string `json:"url"`
	Unit   string `json:"unit"` // shown after the number: "%", " tok/s", or nothing
}

var benches = []Bench{
	{"intelligence", "Intelligence", "Artificial Analysis Intelligence Index: reasoning, knowledge, maths and coding tests in one score", "Artificial Analysis", "https://artificialanalysis.ai", ""},
	{"terminal", "Terminal-Bench", "Share of hard real-world tasks an agent finishes in a terminal", "Terminal-Bench 2.0", "https://www.tbench.ai/leaderboard/terminal-bench/2.0", "%"},
	{"agent", "Agent Arena", "How often people prefer its work as a coding agent, in blind side-by-sides", "LMArena", "https://lmarena.ai/leaderboard", ""},
	{"webdev", "WebDev Arena", "People's blind votes on web apps it builds (Elo)", "LMArena", "https://lmarena.ai/leaderboard", ""},
	{"text", "Text Arena", "People's blind votes on its chat answers (Elo)", "LMArena", "https://lmarena.ai/leaderboard", ""},
	{"speed", "Speed", "Output tokens per second", "Artificial Analysis", "https://artificialanalysis.ai", " tok/s"},
}

// CatalogModel is one model, as a session runs it.
type CatalogModel struct {
	ID       string             `json:"id"`   // what Claude Code runs: claude-opus-5-5, openrouter/z-ai/glm-5.4
	Key      string             `json:"key"`  // OpenRouter's id, which stays when the route changes (a plan sign-in)
	Name     string             `json:"name"` // GLM-5.4
	Lab      string             `json:"lab"`  // Z.ai
	Site     string             `json:"site,omitempty"`
	Released int64              `json:"released"`
	Context  int                `json:"context"`
	In       float64            `json:"in"`   // $ per million input tokens at OpenRouter's price
	Out      float64            `json:"out"`  // and output
	Plan     string             `json:"plan"` // claude or chatgpt: your plan; openrouter: paid from its credit
	Open     bool               `json:"open,omitempty"`
	Scores   map[string]float64 `json:"scores"`
	Variants map[string]string  `json:"variants,omitempty"` // the effort a score was measured at
}

type Catalog struct {
	Models  []CatalogModel `json:"models"` // best Intelligence first
	Benches []Bench        `json:"benches"`
	Alerts  []string       `json:"alerts"` // new models near the top, not dismissed yet, newest first
	Updated int64          `json:"updated"`
}

var (
	catalogFile = filepath.Join(home, ".local/state/agentd/catalog.json")
	knownFile   = filepath.Join(home, ".local/state/agentd/catalog-known.json")
)

var catalog struct {
	sync.Mutex
	c     Catalog
	known map[string]bool // every model key seen so far; a new one may be announced
}

// The sites whose icons stand for OpenRouter's labs (agentd /favicon fetches them).
var labSites = map[string]string{
	"anthropic": "anthropic.com", "openai": "openai.com", "google": "gemini.google.com",
	"x-ai": "x.ai", "meta": "meta.ai", "meta-llama": "meta.ai", "deepseek": "deepseek.com",
	"mistralai": "mistral.ai", "qwen": "qwen.ai", "moonshotai": "moonshot.ai", "z-ai": "z.ai",
	"minimax": "minimax.io", "amazon": "aws.amazon.com", "stepfun": "stepfun.com",
	"baidu": "baidu.com", "nvidia": "nvidia.com", "cohere": "cohere.com",
	"microsoft": "microsoft.com", "bytedance-seed": "seed.bytedance.com", "xiaomi": "xiaomi.com",
	"inclusionai": "inclusionai.github.io", "tencent": "tencent.com", "ibm-granite": "ibm.com",
}

func (d *daemon) handleCatalog(w http.ResponseWriter, r *http.Request) {
	catalog.Lock()
	defer catalog.Unlock()
	writeJSON(w, catalog.c)
}

// handleCatalogDismiss takes a model off the alerts {"ID"}.
func (d *daemon) handleCatalogDismiss(w http.ResponseWriter, r *http.Request) {
	body, ok := decode(r)
	if !ok {
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}
	catalog.Lock()
	catalog.c.Alerts = slices.DeleteFunc(catalog.c.Alerts, func(id string) bool { return id == body["ID"] })
	saveCatalog()
	catalog.Unlock()
	writeJSON(w, map[string]bool{"ok": true})
}

func saveCatalog() {
	if b, err := json.Marshal(catalog.c); err == nil {
		os.WriteFile(catalogFile, b, 0o600)
	}
	ids := make([]string, 0, len(catalog.known))
	for id := range catalog.known {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	if b, err := json.Marshal(ids); err == nil {
		os.WriteFile(knownFile, b, 0o600)
	}
}

// catalogLoop serves the last catalog at once, then refreshes it now and every 6 hours.
func (d *daemon) catalogLoop() {
	catalog.Lock()
	json.Unmarshal([]byte(readFile(catalogFile)), &catalog.c)
	var ids []string
	if json.Unmarshal([]byte(readFile(knownFile)), &ids) == nil {
		catalog.known = map[string]bool{}
		for _, id := range ids {
			catalog.known[id] = true
		}
	}
	catalog.Unlock()
	for {
		if models, err := buildCatalog(); err != nil {
			log.Printf("catalog: %v", err)
		} else {
			d.updateCatalog(models)
		}
		select {
		case <-time.After(6 * time.Hour):
		case <-catalogKick:
		}
	}
}

// catalogKick rebuilds the catalog now, e.g. once ChatGPT signs in or out (its models move
// between your plan and OpenRouter).
var catalogKick = make(chan struct{}, 1)

func refreshCatalogSoon() {
	select {
	case catalogKick <- struct{}{}:
	default:
	}
}

// updateCatalog takes a fresh build and announces the models in it that are new and strong.
func (d *daemon) updateCatalog(models []CatalogModel) {
	catalog.Lock()
	first := catalog.known == nil // the first build only learns what exists
	if first {
		catalog.known = map[string]bool{}
	}
	var fresh []CatalogModel
	for _, m := range models {
		known := catalog.known[m.Key] || catalog.known[m.ID] // ids: what earlier builds kept
		catalog.known[m.Key] = true
		if !known {
			// An old model that only now got a score isn't news
			if !first && time.Since(time.Unix(m.Released, 0)) < 60*24*time.Hour {
				if why := standout(m, models); why != "" {
					fresh = append(fresh, m)
					catalog.c.Alerts = append([]string{m.ID}, catalog.c.Alerts...)
					go d.announce(m, why)
				}
			}
		}
	}
	// Alerts of models that left the catalog go too
	catalog.c.Alerts = slices.DeleteFunc(catalog.c.Alerts, func(id string) bool {
		return !slices.ContainsFunc(models, func(m CatalogModel) bool { return m.ID == id })
	})
	catalog.c.Models, catalog.c.Benches, catalog.c.Updated = models, benches, time.Now().Unix()
	saveCatalog()
	catalog.Unlock()
	if err := writePicker(models); err != nil {
		log.Printf("catalog: model picker: %v", err)
	}
	log.Printf("catalog: %d models, %d new near the top", len(models), len(fresh))
}

// writePicker lists the catalog in Claude Code's model picker (modelPicker in
// ~/.claude/settings.json, after its built-in rows), so every session (its /model) and Handy can
// pick any of them. Other labs' models only work through a model gateway (ANTHROPIC_BASE_URL),
// so without one it lists Claude's alone. It leaves the file alone when the list is the same.
func writePicker(models []CatalogModel) error {
	path := filepath.Join(home, ".claude/settings.json")
	b, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	var settings map[string]any
	if err := json.Unmarshal(b, &settings); err != nil {
		return err
	}
	env, _ := settings["env"].(map[string]any)
	gateway := env["ANTHROPIC_BASE_URL"] != nil && env["ANTHROPIC_BASE_URL"] != "" || os.Getenv("ANTHROPIC_BASE_URL") != ""
	var options []map[string]string
	for _, m := range models {
		if !gateway && m.Plan != "claude" {
			continue
		}
		var parts []string
		if v, ok := m.Scores["intelligence"]; ok {
			parts = append(parts, fmt.Sprintf("Intelligence %g", v))
		}
		if v, ok := m.Scores["terminal"]; ok {
			parts = append(parts, fmt.Sprintf("Terminal-Bench %.0f%%", v))
		}
		if m.Plan == "claude" {
			parts = append(parts, "Claude plan")
		} else if m.Plan == "chatgpt" {
			parts = append(parts, "ChatGPT plan")
		} else {
			parts = append(parts, fmt.Sprintf("$%g/$%g per M", m.In, m.Out))
		}
		options = append(options, map[string]string{"model": m.ID, "label": m.Name + " · " + m.Lab, "description": strings.Join(parts, " · ")})
	}
	picker := map[string]any{"options": options}
	old, _ := json.Marshal(settings["modelPicker"])
	now, _ := json.Marshal(picker)
	if string(old) == string(now) {
		return nil
	}
	settings["modelPicker"] = picker
	var out bytes.Buffer
	enc := json.NewEncoder(&out)
	enc.SetEscapeHTML(false) // hooks' commands keep their && and >
	enc.SetIndent("", "  ")
	if err := enc.Encode(settings); err != nil {
		return err
	}
	tmp := path + ".agentd"
	if err := os.WriteFile(tmp, out.Bytes(), 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// standout says how a model ranks near the top (top 10 by Intelligence, Terminal-Bench or
// Agent Arena), or "" when it doesn't.
func standout(m CatalogModel, all []CatalogModel) string {
	var parts []string
	for _, b := range []string{"intelligence", "terminal", "agent"} {
		v, ok := m.Scores[b]
		if !ok {
			continue
		}
		rank := 1
		for _, o := range all {
			if o.Scores[b] > v {
				rank++
			}
		}
		if rank <= 10 {
			name := b
			for _, x := range benches {
				if x.Key == b {
					name = x.Name
				}
			}
			parts = append(parts, fmt.Sprintf("#%d on %s", rank, name))
		}
	}
	return strings.Join(parts, ", ")
}

// announce notifies every device of a new model, from one machine only: the online one whose
// name sorts first (every machine builds the same catalog).
func (d *daemon) announce(m CatalogModel, why string) {
	if !d.leadsMachines() {
		return
	}
	d.mu.Lock()
	devices, u := append([]string(nil), d.push.Devices...), d.push.URL
	d.mu.Unlock()
	payload := map[string]any{
		"aps": map[string]any{
			"alert":     map[string]string{"title": "New model: " + m.Name, "body": m.Lab + " · " + why},
			"sound":     "default",
			"thread-id": "models",
		},
		"host": d.name, "url": u, "kind": "model", "model": m.ID,
	}
	log.Printf("announce %s (%s), to %d device(s)", m.ID, why, len(devices))
	for _, t := range devices {
		if err := d.apns.sendAs("alert", t, payload, true); err != nil {
			log.Printf("announce: %v", err)
		}
	}
}

func (d *daemon) leadsMachines() bool {
	for _, m := range listMachines() { // none when they can't be read: better twice than never
		if m.Online && m.Name < d.name {
			return false
		}
	}
	return true
}

// buildCatalog gathers the models and their scores. OpenRouter's list is required (it says
// what exists and can use tools); each benchmark source is optional.
func buildCatalog() ([]CatalogModel, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	var or struct {
		Data []struct {
			ID            string `json:"id"`
			Name          string `json:"name"`
			Created       int64  `json:"created"`
			ContextLength int    `json:"context_length"`
			Pricing       struct {
				Prompt     string `json:"prompt"`
				Completion string `json:"completion"`
			} `json:"pricing"`
			Architecture struct {
				Output []string `json:"output_modalities"`
			} `json:"architecture"`
			Params     []string `json:"supported_parameters"`
			Open       bool     `json:"is_open_weight"`
			Benchmarks struct {
				AA map[string]*float64 `json:"artificial_analysis"`
			} `json:"benchmarks"`
		} `json:"data"`
	}
	if err := getJSON(ctx, "https://openrouter.ai/api/v1/models", nil, &or); err != nil {
		return nil, fmt.Errorf("openrouter: %w", err)
	}

	// Scores by normalized model name, from the other sources
	ext := map[string]map[string]scored{}
	add := func(bench string, got map[string]scored, err error) {
		if err != nil {
			log.Printf("catalog: %s: %v", bench, err)
		}
		for name, s := range got {
			if ext[name] == nil {
				ext[name] = map[string]scored{}
			}
			ext[name][bench] = s
		}
	}
	tb, err := terminalBench(ctx)
	add("terminal", tb, err)
	for _, a := range []struct{ config, bench, field string }{{"agent", "agent", "score"}, {"webdev", "webdev", "rating"}, {"text", "text", "rating"}} {
		got, err := arena(ctx, a.config, a.field)
		if a.bench == "agent" {
			for k, s := range got {
				s.v = math.Round(s.v*1000) / 10 // a share: as points out of 100
				got[k] = s
			}
		}
		add(a.bench, got, err)
	}
	aa, err := analysis(ctx)
	for name, s := range aa {
		if ext[name] == nil {
			ext[name] = map[string]scored{}
		}
		for b, v := range s {
			ext[name][b] = v
		}
	}
	if err != nil {
		log.Printf("catalog: artificial analysis: %v", err)
	}

	// OpenAI's models on your ChatGPT plan, when this machine is signed in
	onPlan := map[string]bool{}
	if plan, err := chatgptModels(); err == nil {
		for _, m := range plan {
			onPlan[m.Slug] = true
		}
	}

	var models []CatalogModel
	for _, x := range or.Data {
		lab, slug, _ := strings.Cut(x.ID, "/")
		if strings.ContainsAny(x.ID, ":~") || !slices.Contains(x.Params, "tools") || x.ContextLength < 128000 ||
			!slices.Equal(x.Architecture.Output, []string{"text"}) {
			continue
		}
		labName, name, ok := strings.Cut(x.Name, ": ")
		if !ok {
			labName, name = lab, x.Name
		}
		m := CatalogModel{ID: "openrouter/" + x.ID, Key: x.ID, Name: name, Lab: labName, Site: labSites[lab], Released: x.Created,
			Context: x.ContextLength, Plan: "openrouter", Open: x.Open, Scores: map[string]float64{}, Variants: map[string]string{}}
		if lab == "anthropic" {
			m.ID, m.Plan = strings.ReplaceAll(slug, ".", "-"), "claude"
		}
		if lab == "openai" && onPlan[slug] {
			m.ID, m.Plan = "chatgpt/"+slug, "chatgpt"
		}
		m.In, _ = strconv.ParseFloat(x.Pricing.Prompt, 64)
		m.Out, _ = strconv.ParseFloat(x.Pricing.Completion, 64)
		m.In, m.Out = math.Round(m.In*1e8)/100, math.Round(m.Out*1e8)/100
		if v := x.Benchmarks.AA["intelligence_index"]; v != nil {
			m.Scores["intelligence"] = *v
		}
		for b, s := range ext[normName(name)] {
			if _, have := m.Scores[b]; !have {
				m.Scores[b] = s.v
				if s.variant != "" {
					m.Variants[b] = s.variant
				}
			}
		}
		// Unscored models (and speed alone) say nothing to rank by
		if len(m.Scores) == 0 || (len(m.Scores) == 1 && m.Scores["speed"] > 0) {
			continue
		}
		models = append(models, m)
	}
	sort.SliceStable(models, func(i, j int) bool {
		a, b := models[i].Scores["intelligence"], models[j].Scores["intelligence"]
		if a != b {
			return a > b
		}
		return models[i].Released > models[j].Released
	})
	return models, nil
}

// scored is a model's best score on a benchmark and the effort it was measured at.
type scored struct {
	v       float64
	variant string
}

var parens = regexp.MustCompile(`\s*\(([^)]*)\)`)

// normName matches one model's names across sources: "OpenAI: GPT-6.3 Astra",
// "GPT-6.3 Astra (Max)" and "gpt-6.3-astra" are all "gpt63astra".
func normName(s string) string {
	if _, after, ok := strings.Cut(s, ": "); ok {
		s = after
	}
	s = parens.ReplaceAllString(s, "")
	var b strings.Builder
	for _, r := range strings.ToLower(s) {
		if unicode.IsLetter(r) || unicode.IsDigit(r) {
			b.WriteRune(r)
		}
	}
	return b.String()
}

// best keeps each model's highest score over its variants (efforts).
func best(into map[string]scored, name string, v float64) {
	n := normName(name)
	variant := ""
	if m := parens.FindStringSubmatch(name); m != nil {
		variant, _, _ = strings.Cut(m[1], ",")
		variant = effortLabel(variant)
	}
	if s, ok := into[n]; !ok || v > s.v {
		into[n] = scored{v, variant}
	}
}

// effortLabel spells efforts one way: Low, Medium, High, xHigh, Max.
func effortLabel(s string) string {
	s = strings.TrimSpace(s)
	switch l := strings.ToLower(s); l {
	case "xhigh":
		return "xHigh"
	case "low", "medium", "high", "max", "minimal", "none":
		return strings.ToUpper(l[:1]) + l[1:]
	}
	return s
}

// terminalBench reads the Terminal-Bench 2.0 leaderboard page (its data is embedded).
func terminalBench(ctx context.Context) (map[string]scored, error) {
	b, err := fetchURL(ctx, "https://www.tbench.ai/leaderboard/terminal-bench/2.0", nil)
	if err != nil {
		return nil, err
	}
	page := strings.ReplaceAll(string(b), `\"`, `"`)
	label := regexp.MustCompile(`"model_display":\[?\{([^}]*?)"label":"([^"]+)"`)
	acc := regexp.MustCompile(`"accuracy":([0-9.]+)`)
	effort := regexp.MustCompile(`"reasoning_effort":"([^"]+)"`)
	out := map[string]scored{}
	for _, entry := range strings.Split(page, `"leaderboard_id":`)[1:] {
		l, a := label.FindStringSubmatch(entry), acc.FindStringSubmatch(entry)
		if l == nil || a == nil {
			continue
		}
		v, _ := strconv.ParseFloat(a[1], 64)
		name := l[2]
		// Anthropic's entries say "Opus 5.5"
		if strings.Contains(l[1], "anthropic.com") && !strings.HasPrefix(name, "Claude") {
			name = "Claude " + name
		}
		if e := effort.FindStringSubmatch(entry); e != nil {
			name += " (" + strings.ToUpper(e[1][:1]) + e[1][1:] + ")"
		}
		best(out, name, v)
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("no results on the page (did its layout change?)")
	}
	return out, nil
}

// arena reads one LMArena leaderboard's overall ranking (Hugging Face's dataset of it).
func arena(ctx context.Context, config, field string) (map[string]scored, error) {
	out := map[string]scored{}
	for offset := 0; ; offset += 100 {
		q := url.Values{"dataset": {"lmarena-ai/leaderboard-dataset"}, "config": {config}, "split": {"latest"},
			"where": {`"category"='overall'`}, "offset": {strconv.Itoa(offset)}, "length": {"100"}}
		var page struct {
			Rows []struct {
				Row map[string]any `json:"row"`
			} `json:"rows"`
			Total int `json:"num_rows_total"`
		}
		if err := getJSON(ctx, "https://datasets-server.huggingface.co/filter?"+q.Encode(), nil, &page); err != nil {
			return out, err
		}
		for _, r := range page.Rows {
			name, _ := r.Row["model_name"].(string)
			if v, ok := r.Row[field].(float64); ok && name != "" {
				if field == "rating" {
					v = math.Round(v)
				}
				best(out, name, v)
			}
		}
		if offset+100 >= page.Total {
			return out, nil
		}
	}
}

// analysis reads Artificial Analysis's free data (its key is ARTIFICIAL_ANALYSIS_API_KEY in
// env.zsh): Intelligence for models OpenRouter has no score for, and speed.
func analysis(ctx context.Context) (map[string]map[string]scored, error) {
	key := ""
	for _, kv := range zshEnv("ARTIFICIAL_ANALYSIS_API_KEY") {
		if v, ok := strings.CutPrefix(kv, "ARTIFICIAL_ANALYSIS_API_KEY="); ok {
			key = v
		}
	}
	if key == "" {
		return nil, fmt.Errorf("no ARTIFICIAL_ANALYSIS_API_KEY in env.zsh")
	}
	intel, speed := map[string]scored{}, map[string]scored{}
	for p := 1; p <= 20; p++ {
		var page struct {
			Data []struct {
				Name  string `json:"name"`
				Evals struct {
					Intelligence *float64 `json:"artificial_analysis_intelligence_index"`
				} `json:"evaluations"`
				Perf *struct {
					TPS *float64 `json:"mean_output_tokens_per_second"`
				} `json:"performance_v3"`
			} `json:"data"`
			Pagination struct {
				More bool `json:"has_more"`
			} `json:"pagination"`
		}
		u := "https://artificialanalysis.ai/api/v2/language/models/free?page=" + strconv.Itoa(p)
		if err := getJSON(ctx, u, map[string]string{"x-api-key": key}, &page); err != nil {
			return nil, err
		}
		for _, x := range page.Data {
			if x.Evals.Intelligence != nil {
				best(intel, x.Name, *x.Evals.Intelligence)
			}
			if x.Perf != nil && x.Perf.TPS != nil {
				best(speed, x.Name, math.Round(*x.Perf.TPS))
			}
		}
		if !page.Pagination.More {
			break
		}
	}
	out := map[string]map[string]scored{}
	for _, m := range []struct {
		bench string
		got   map[string]scored
	}{{"intelligence", intel}, {"speed", speed}} {
		for n, s := range m.got {
			if out[n] == nil {
				out[n] = map[string]scored{}
			}
			if m.bench == "speed" {
				s.variant = ""
			}
			out[n][m.bench] = s
		}
	}
	return out, nil
}

func fetchURL(ctx context.Context, u string, headers map[string]string) ([]byte, error) {
	req, err := http.NewRequestWithContext(ctx, "GET", u, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "agentd")
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(io.LimitReader(resp.Body, 32<<20))
	if err == nil && resp.StatusCode != http.StatusOK {
		err = fmt.Errorf("%s: %s", resp.Status, strings.TrimSpace(string(b[:min(len(b), 200)])))
	}
	return b, err
}

func getJSON(ctx context.Context, u string, headers map[string]string, out any) error {
	b, err := fetchURL(ctx, u, headers)
	if err != nil {
		return err
	}
	return json.Unmarshal(b, out)
}
