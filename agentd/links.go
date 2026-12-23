package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/srwiley/oksvg"
	"github.com/srwiley/rasterx"
	"image"
	"image/png"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"syscall"
	"time"
)

// LinkInfo is what a link in a chat points at, when agentd knows the kind: a GitHub PR, issue
// or Actions run, a Linear ticket, a marshal integration. Kind "" is any other link.
type LinkInfo struct {
	Kind   string `json:"kind"` // pr, issue, run, linear, marshal or ""
	Title  string `json:"title"`
	State  string `json:"state"`  // e.g. Open, Merged, In Progress, Failed
	Tone   string `json:"tone"`   // good, bad, busy, done or neutral: the state's colour
	Detail string `json:"detail"` // checks, reviews, assignee, marshal's description
}

var (
	ghPull    = regexp.MustCompile(`^/([^/]+)/([^/]+)/pull/(\d+)`)
	ghIssue   = regexp.MustCompile(`^/([^/]+)/([^/]+)/issues/(\d+)`)
	ghRun     = regexp.MustCompile(`^/([^/]+)/([^/]+)/actions/runs/(\d+)`)
	linearKey = regexp.MustCompile(`^/[^/]+/issue/([A-Za-z]+-\d+)`)
	marshalID = regexp.MustCompile(`^/integrations/([A-Za-z]+-\d+)`)

	linkCache   = map[string]linkEntry{}
	linkCacheMu sync.Mutex
)

// marshals: each marshal's host and the GitHub org whose PRs it integrates.
var marshals = map[string]string{"marshal.cedana.ai": "cedana"}

type linkEntry struct {
	info LinkInfo
	at   time.Time
}

// handleLink describes one link (?url=), cached for a minute: a chat asks for each link it shows.
func (d *daemon) handleLink(w http.ResponseWriter, r *http.Request) {
	u, err := url.Parse(r.URL.Query().Get("url"))
	if err != nil || (u.Scheme != "https" && u.Scheme != "http") {
		http.Error(w, "need url", http.StatusBadRequest)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 20*time.Second)
	defer cancel()
	info, err := cachedLink(ctx, u)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
		return
	}
	writeJSON(w, info)
}

// cachedLink is describeLink, kept a minute: the app asks for each link it shows, and
// ranking a session's links (refs.go) asks too.
func cachedLink(ctx context.Context, u *url.URL) (LinkInfo, error) {
	key := u.String()
	linkCacheMu.Lock()
	e, ok := linkCache[key]
	linkCacheMu.Unlock()
	if ok && time.Since(e.at) < time.Minute {
		return e.info, nil
	}
	info, err := describeLink(ctx, u)
	if err != nil {
		return info, err
	}
	linkCacheMu.Lock()
	if len(linkCache) > 500 {
		clear(linkCache)
	}
	linkCache[key] = linkEntry{info, time.Now()}
	linkCacheMu.Unlock()
	return info, nil
}

func describeLink(ctx context.Context, u *url.URL) (LinkInfo, error) {
	host := strings.TrimPrefix(strings.ToLower(u.Hostname()), "www.")
	switch {
	case host == "github.com" && ghPull.MatchString(u.Path):
		m := ghPull.FindStringSubmatch(u.Path)
		return pullInfo(ctx, fmt.Sprintf("https://github.com/%s/%s/pull/%s", m[1], m[2], m[3]))
	case host == "github.com" && ghIssue.MatchString(u.Path):
		m := ghIssue.FindStringSubmatch(u.Path)
		return issueInfo(ctx, fmt.Sprintf("https://github.com/%s/%s/issues/%s", m[1], m[2], m[3]))
	case host == "github.com" && ghRun.MatchString(u.Path):
		m := ghRun.FindStringSubmatch(u.Path)
		return runInfo(ctx, m[1]+"/"+m[2], m[3])
	case host == "linear.app" && linearKey.MatchString(u.Path):
		return linearInfo(ctx, strings.ToUpper(linearKey.FindStringSubmatch(u.Path)[1]))
	case marshals[host] != "" && marshalID.MatchString(u.Path):
		return marshalInfo(ctx, marshals[host], strings.ToUpper(marshalID.FindStringSubmatch(u.Path)[1]))
	}
	return LinkInfo{}, nil
}

func ghJSON(ctx context.Context, out any, args ...string) error {
	cmd := exec.CommandContext(ctx, "gh", args...)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	b, err := cmd.Output()
	if err != nil {
		if s := strings.TrimSpace(stderr.String()); s != "" {
			return errors.New("gh: " + s)
		}
		return err
	}
	return json.Unmarshal(b, out)
}

// check is one entry of a PR's statusCheckRollup: a check run or a commit status.
type check struct {
	Name, Status, Conclusion string // check runs
	Context, State           string // commit statuses
	Description              string
}

type pull struct {
	Title             string
	State             string // OPEN, CLOSED, MERGED
	IsDraft           bool
	ReviewDecision    string
	HeadRefOid        string
	StatusCheckRollup []check
}

func viewPull(ctx context.Context, ref string) (pull, error) {
	var p pull
	err := ghJSON(ctx, &p, "pr", "view", ref, "--json", "title,state,isDraft,reviewDecision,headRefOid,statusCheckRollup")
	return p, err
}

func pullInfo(ctx context.Context, ref string) (LinkInfo, error) {
	p, err := viewPull(ctx, ref)
	if err != nil {
		return LinkInfo{}, err
	}
	info := LinkInfo{Kind: "pr", Title: p.Title}
	switch {
	case p.State == "MERGED":
		info.State, info.Tone = "Merged", "done"
	case p.State == "CLOSED":
		info.State, info.Tone = "Closed", "neutral"
	default:
		info.State, info.Tone = "Open", "good"
		if p.IsDraft {
			info.State, info.Tone = "Draft", "neutral"
		}
		failing, running := 0, 0
		for _, c := range p.StatusCheckRollup {
			switch {
			case c.Status != "" && c.Status != "COMPLETED", c.State == "PENDING" || c.State == "EXPECTED":
				running++
			case c.Conclusion == "FAILURE" || c.Conclusion == "TIMED_OUT" || c.Conclusion == "STARTUP_FAILURE" ||
				c.State == "FAILURE" || c.State == "ERROR":
				failing++
			}
		}
		parts := []string{}
		switch {
		case failing > 0:
			parts, info.Tone = append(parts, plural(failing, "check")+" failing"), "bad"
		case running > 0:
			parts, info.Tone = append(parts, "Checks running"), "busy"
		case len(p.StatusCheckRollup) > 0:
			parts = append(parts, "Checks passed")
		}
		switch p.ReviewDecision {
		case "APPROVED":
			parts = append(parts, "Approved")
		case "CHANGES_REQUESTED":
			parts = append(parts, "Changes requested")
		}
		info.Detail = strings.Join(parts, " · ")
	}
	return info, nil
}

func plural(n int, s string) string {
	if n == 1 {
		return "1 " + s
	}
	return fmt.Sprintf("%d %ss", n, s)
}

func issueInfo(ctx context.Context, ref string) (LinkInfo, error) {
	var i struct{ Title, State, StateReason string }
	if err := ghJSON(ctx, &i, "issue", "view", ref, "--json", "title,state,stateReason"); err != nil {
		return LinkInfo{}, err
	}
	info := LinkInfo{Kind: "issue", Title: i.Title, State: "Open", Tone: "good"}
	if i.State == "CLOSED" {
		info.State, info.Tone = "Closed", "done"
		if i.StateReason == "NOT_PLANNED" {
			info.State, info.Tone = "Not planned", "neutral"
		}
	}
	return info, nil
}

func runInfo(ctx context.Context, repo, id string) (LinkInfo, error) {
	var run struct{ DisplayTitle, WorkflowName, Status, Conclusion string }
	if err := ghJSON(ctx, &run, "run", "view", id, "-R", repo, "--json", "displayTitle,workflowName,status,conclusion"); err != nil {
		return LinkInfo{}, err
	}
	info := LinkInfo{Kind: "run", Title: run.WorkflowName, Detail: run.DisplayTitle}
	switch {
	case run.Status != "completed":
		info.State, info.Tone = "Running", "busy"
		if run.Status == "queued" || run.Status == "waiting" || run.Status == "pending" {
			info.State = "Queued"
		}
	case run.Conclusion == "success":
		info.State, info.Tone = "Passed", "good"
	case run.Conclusion == "failure" || run.Conclusion == "timed_out" || run.Conclusion == "startup_failure":
		info.State, info.Tone = "Failed", "bad"
	default: // cancelled, skipped, neutral
		info.State, info.Tone = capitalize(run.Conclusion), "neutral"
	}
	return info, nil
}

func capitalize(s string) string {
	if s == "" {
		return s
	}
	return strings.ToUpper(s[:1]) + strings.ReplaceAll(s[1:], "_", " ")
}

// linearInfo reads a ticket with LINEAR_API_KEY (a personal key, in env.zsh).
func linearInfo(ctx context.Context, id string) (LinkInfo, error) {
	info := LinkInfo{Kind: "linear", Title: id}
	key := ""
	for _, kv := range zshEnv("LINEAR_API_KEY") {
		if v, ok := strings.CutPrefix(kv, "LINEAR_API_KEY="); ok {
			key = v
		}
	}
	if key == "" {
		info.Detail = "Add LINEAR_API_KEY to env.zsh for its status"
		return info, nil
	}
	q, _ := json.Marshal(map[string]any{
		"query":     `query($id: String!) { issue(id: $id) { title state { name type } assignee { name } } }`,
		"variables": map[string]string{"id": id},
	})
	req, _ := http.NewRequestWithContext(ctx, "POST", "https://api.linear.app/graphql", bytes.NewReader(q))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", key)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return info, err
	}
	defer resp.Body.Close()
	var out struct {
		Data struct {
			Issue *struct {
				Title    string
				State    struct{ Name, Type string }
				Assignee *struct{ Name string }
			}
		}
		Errors []struct{ Message string }
	}
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		return info, fmt.Errorf("linear: %s", resp.Status)
	}
	if len(out.Errors) > 0 {
		return info, errors.New("linear: " + out.Errors[0].Message)
	}
	i := out.Data.Issue
	if i == nil {
		return info, nil
	}
	info.Title, info.State = id+": "+i.Title, i.State.Name
	switch i.State.Type {
	case "started":
		info.Tone = "busy"
	case "completed":
		info.Tone = "done"
	default: // backlog, unstarted, triage, canceled
		info.Tone = "neutral"
	}
	if i.Assignee != nil {
		info.Detail = i.Assignee.Name
	}
	return info, nil
}

// marshalInfo: a marshal integration is named after its Linear ticket, and marshal posts its
// progress as the "Integration" commit status on each of the group's PRs (titled "CED-N: …").
// So it's read from GitHub, the newest open PR of the group first; with none open and one
// merged, the integration is Merged.
func marshalInfo(ctx context.Context, org, id string) (LinkInfo, error) {
	info := LinkInfo{Kind: "marshal", Title: "Integration " + id}
	var prs []struct {
		URL   string
		State string
	}
	if err := ghJSON(ctx, &prs, "search", "prs", id, "--owner", org, "--match", "title", "--sort", "updated",
		"--json", "url,state", "--limit", "10"); err != nil {
		return info, err
	}
	merged := false
	for _, pr := range prs {
		if pr.State == "open" {
			merged = false
			break
		}
		merged = merged || pr.State == "merged"
	}
	for _, open := range []bool{true, false} {
		for _, pr := range prs {
			if (pr.State == "open") != open {
				continue
			}
			p, err := viewPull(ctx, pr.URL)
			if err != nil {
				return info, err
			}
			// gh's rollup leaves out a status's description: read the commit's statuses
			m := ghPull.FindStringSubmatch(strings.TrimPrefix(pr.URL, "https://github.com"))
			if m == nil {
				continue
			}
			var st struct {
				Statuses []struct{ Context, State, Description string }
			}
			if err := ghJSON(ctx, &st, "api", fmt.Sprintf("repos/%s/%s/commits/%s/status", m[1], m[2], p.HeadRefOid)); err != nil {
				return info, err
			}
			for _, c := range st.Statuses {
				if c.Context != "Integration" {
					continue
				}
				info.Detail = c.Description
				switch c.State {
				case "success":
					info.State, info.Tone = "Passed", "good"
				case "failure", "error":
					info.State, info.Tone = "Failed", "bad"
				default:
					info.State, info.Tone = "Running", "busy"
				}
				if merged {
					info.State, info.Tone = "Merged", "done"
				}
				return info, nil
			}
		}
	}
	return info, nil
}

// Favicons

var (
	faviconDir  = filepath.Join(home, ".local/state/agentd/favicons")
	hostName    = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$`)
	iconLink    = regexp.MustCompile(`(?is)<link\b[^>]*>`)
	attr        = regexp.MustCompile(`(?is)\b(rel|href)\s*=\s*("([^"]*)"|'([^']*)'|([^\s>]+))`)
	faviconLock sync.Mutex
)

// publicClient fetches only from public addresses: a link's host comes from chat text, so
// it must not reach this machine's or its network's own services.
var publicClient = &http.Client{
	Timeout: 10 * time.Second,
	Transport: &http.Transport{
		DialContext: (&net.Dialer{Timeout: 5 * time.Second, Control: func(_, address string, _ syscall.RawConn) error {
			host, _, _ := net.SplitHostPort(address)
			ip := net.ParseIP(host)
			if ip == nil || !ip.IsGlobalUnicast() || ip.IsPrivate() {
				return errors.New("not a public address: " + host)
			}
			return nil
		}}).DialContext,
	},
	CheckRedirect: func(req *http.Request, via []*http.Request) error {
		if len(via) >= 5 || req.URL.Scheme != "https" {
			return errors.New("redirect refused")
		}
		return nil
	},
}

// handleFavicon serves a site's icon (?host=), fetched here and kept: the phone never contacts
// the site. A site without one is asked again after a day.
func (d *daemon) handleFavicon(w http.ResponseWriter, r *http.Request) {
	host := strings.ToLower(r.URL.Query().Get("host"))
	if !hostName.MatchString(host) || len(host) > 253 {
		http.Error(w, "need host", http.StatusBadRequest)
		return
	}
	faviconLock.Lock() // one fetch per host at a time; a chat asks for many icons at once
	defer faviconLock.Unlock()
	path, miss := filepath.Join(faviconDir, host), filepath.Join(faviconDir, host+".none")
	if b, err := os.ReadFile(path); err == nil {
		serveIcon(w, b)
		return
	}
	if st, err := os.Stat(miss); err == nil && time.Since(st.ModTime()) < 24*time.Hour {
		http.Error(w, "no icon", http.StatusNotFound)
		return
	}
	os.MkdirAll(faviconDir, 0o755)
	b := fetchFavicon(r.Context(), host)
	if b == nil {
		if r.Context().Err() != nil {
			return // the app gave up (a chat asks for many at once): not a miss
		}
		os.WriteFile(miss, nil, 0o644)
		http.Error(w, "no icon", http.StatusNotFound)
		return
	}
	os.WriteFile(path, b, 0o644)
	os.Remove(miss)
	serveIcon(w, b)
}

func serveIcon(w http.ResponseWriter, b []byte) {
	w.Header().Set("Content-Type", http.DetectContentType(b))
	w.Header().Set("Cache-Control", "max-age=604800")
	w.Write(b)
}

// fetchFavicon tries the icons the home page names (the largest apple-touch-icon looks best
// on a phone), then /favicon.ico, then the SVG ones, drawn here as PNG (the app can't draw
// SVG from data).
func fetchFavicon(ctx context.Context, host string) []byte {
	base, _ := url.Parse("https://" + host + "/")
	var touch, icons, svgs []string
	if page := get(ctx, base.String(), 1<<20); page != nil {
		for _, tag := range iconLink.FindAllString(string(page), -1) {
			rel, href := "", ""
			for _, m := range attr.FindAllStringSubmatch(tag, -1) {
				v := m[3] + m[4] + m[5]
				if strings.EqualFold(m[1], "rel") {
					rel = strings.ToLower(v)
				} else {
					href = v
				}
			}
			if href == "" {
				continue
			}
			ref, err := base.Parse(strings.ReplaceAll(href, "&amp;", "&"))
			if err != nil || ref.Scheme != "https" {
				continue
			}
			switch {
			case !strings.Contains(rel, "icon"):
			case strings.HasSuffix(strings.ToLower(ref.Path), ".svg"):
				svgs = append(svgs, ref.String())
			case strings.Contains(rel, "apple-touch-icon"):
				touch = append(touch, ref.String())
			default:
				icons = append(icons, ref.String())
			}
		}
	}
	for _, c := range append(append(touch, icons...), base.String()+"favicon.ico") {
		b := get(ctx, c, 512<<10)
		if b == nil {
			continue
		}
		if t := http.DetectContentType(b); strings.HasPrefix(t, "image/") && t != "image/svg+xml" {
			return b
		}
	}
	for _, c := range svgs {
		if b := svgToPNG(get(ctx, c, 512<<10), 128); b != nil {
			return b
		}
	}
	return nil
}

// svgToPNG draws an SVG icon as a size-pixel square PNG; nil if it can't.
func svgToPNG(svg []byte, size int) []byte {
	if len(svg) == 0 {
		return nil
	}
	icon, err := oksvg.ReadIconStream(bytes.NewReader(svg), oksvg.IgnoreErrorMode)
	if err != nil || icon.ViewBox.W <= 0 || icon.ViewBox.H <= 0 {
		return nil
	}
	icon.SetTarget(0, 0, float64(size), float64(size))
	img := image.NewRGBA(image.Rect(0, 0, size, size))
	icon.Draw(rasterx.NewDasher(size, size, rasterx.NewScannerGV(size, size, img, img.Bounds())), 1)
	var out bytes.Buffer
	if png.Encode(&out, img) != nil {
		return nil
	}
	for i := 3; i < len(img.Pix); i += 4 { // any pixel not transparent
		if img.Pix[i] != 0 {
			return out.Bytes()
		}
	}
	return nil // drew nothing (an SVG oksvg can't follow)
}

// get fetches a public https URL, up to max bytes; nil on any failure.
func get(ctx context.Context, u string, max int64) []byte {
	req, err := http.NewRequestWithContext(ctx, "GET", u, nil)
	if err != nil {
		return nil
	}
	req.Header.Set("User-Agent", "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko)")
	resp, err := publicClient.Do(req)
	if err != nil {
		return nil
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, max))
	if err != nil || len(b) == 0 {
		return nil
	}
	return b
}
