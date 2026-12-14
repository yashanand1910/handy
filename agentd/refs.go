package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

// A session's main links: the PRs, issues, runs, Linear tickets and marshal integrations it
// is about, newest mention first, whether written as links or not. The transcript parser
// notes references (findRefs); links() resolves them in the background and the next scan
// shows them.
//
// References, as the parser keeps them:
//   pull:owner/repo#N, issue:owner/repo#N   a GitHub link
//   ref:owner/repo#N, ref:repo#N            "cedana/cedana#1014", "cedana#1014": PR or issue
//   pr:N                                    "PR #1014": in the session's own repo
//   run:owner/repo/ID                       an Actions run's link
//   ticket:CED-2654                         a Linear link, or the id written out
//   marshal:CED-2654                        a marshal integration's link

var (
	refGithub  = regexp.MustCompile(`https://github\.com/([\w.-]+)/([\w.-]+)/(pull|issues|actions/runs)/(\d+)`)
	refLinear  = regexp.MustCompile(`https://linear\.app/[\w-]+/issue/([A-Za-z][A-Za-z0-9]{1,6}-\d+)`)
	refMarshal = regexp.MustCompile(`https://marshal\.cedana\.ai/integrations/([A-Za-z][A-Za-z0-9]{1,6}-\d+)`)
	refTicket  = regexp.MustCompile(`\b([A-Z][A-Z0-9]{1,6}-\d{1,6})\b`)
	refRepoNum = regexp.MustCompile(`(?:^|[\s(\[])((?:[\w.-]+/)?[\w.-]+)#(\d+)\b`)
	refPRNum   = regexp.MustCompile(`(?i)\b(?:PR|pull request)\s*#(\d+)\b`)
	branchKey  = regexp.MustCompile(`(?i)^([a-z][a-z0-9]{1,6}-\d+)\b`)
)

// findRefs lists the references in a text. linksOnly: just full links (a command's output).
func findRefs(text string, linksOnly bool) []string {
	var out []string
	for _, m := range refGithub.FindAllStringSubmatch(text, -1) {
		switch m[3] {
		case "pull":
			out = append(out, "pull:"+m[1]+"/"+m[2]+"#"+m[4])
		case "issues":
			out = append(out, "issue:"+m[1]+"/"+m[2]+"#"+m[4])
		default:
			out = append(out, "run:"+m[1]+"/"+m[2]+"/"+m[4])
		}
	}
	for _, m := range refLinear.FindAllStringSubmatch(text, -1) {
		out = append(out, "ticket:"+strings.ToUpper(m[1]))
	}
	for _, m := range refMarshal.FindAllStringSubmatch(text, -1) {
		out = append(out, "marshal:"+strings.ToUpper(m[1]))
	}
	if linksOnly {
		if len(out) > 3 { // a listing (search results, a log), not the PR it just made
			return nil
		}
		return out
	}
	// Links are done: what's left is written out
	text = refGithub.ReplaceAllString(refLinear.ReplaceAllString(refMarshal.ReplaceAllString(text, ""), ""), "")
	for _, m := range refTicket.FindAllStringSubmatch(text, -1) {
		out = append(out, "ticket:"+m[1])
	}
	for _, m := range refRepoNum.FindAllStringSubmatch(text, -1) {
		out = append(out, "ref:"+m[1]+"#"+m[2])
	}
	for _, m := range refPRNum.FindAllStringSubmatch(text, -1) {
		out = append(out, "pr:"+m[1])
	}
	return out
}

var refsResolved = struct {
	sync.Mutex
	links   map[string][]string // by cwd, branch and refs
	at      map[string]time.Time
	pending map[string]bool
	last    map[string][]string // each session's latest answer, by session id
}{links: map[string][]string{}, at: map[string]time.Time{}, pending: map[string]bool{}, last: map[string][]string{}}

// sessionLinks is a session's main links, newest first. Resolving them takes network calls,
// so it runs in the background: until it's done (and while a re-resolve runs every few
// minutes, for a branch's new PR) the session's last answer stands.
func sessionLinks(id, cwd string, refs []string) []string {
	branch := gitBranch(cwd)
	key := cwd + "\x00" + branch + "\x00" + strings.Join(refs, " ")
	refsResolved.Lock()
	defer refsResolved.Unlock()
	links, ok := refsResolved.links[key]
	if (!ok || time.Since(refsResolved.at[key]) > 5*time.Minute) && !refsResolved.pending[key] {
		refsResolved.pending[key] = true
		go func() {
			out := resolveRefs(cwd, branch, refs)
			refsResolved.Lock()
			defer refsResolved.Unlock()
			if len(refsResolved.links) > 500 {
				clear(refsResolved.links)
				clear(refsResolved.at)
				clear(refsResolved.last)
			}
			refsResolved.links[key], refsResolved.at[key] = out, time.Now()
			delete(refsResolved.pending, key)
		}()
	}
	if !ok {
		return refsResolved.last[id]
	}
	refsResolved.last[id] = links
	return links
}

// gitBranch is the checkout's branch, from its HEAD file ("" when detached or not a repo).
func gitBranch(dir string) string {
	for d := dir; d != "/" && d != "." && d != ""; d = filepath.Dir(d) {
		git := filepath.Join(d, ".git")
		st, err := os.Stat(git)
		if err != nil {
			continue
		}
		if !st.IsDir() { // a worktree: "gitdir: <path>"
			b, _ := os.ReadFile(git)
			git = strings.TrimSpace(strings.TrimPrefix(string(b), "gitdir:"))
		}
		b, _ := os.ReadFile(filepath.Join(git, "HEAD"))
		return strings.TrimPrefix(strings.TrimSpace(string(b)), "ref: refs/heads/")
	}
	return ""
}

func resolveRefs(cwd, branch string, refs []string) []string {
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	// The branch is what the session works on, but it's the oldest fact: mentions come first
	refs = append([]string(nil), refs...)
	if m := branchKey.FindStringSubmatch(branch); m != nil {
		refs = append(refs, "ticket:"+strings.ToUpper(m[1]))
	}
	if branch != "" && !isDefaultBranch(branch) {
		if pr := branchPull(ctx, cwd, branch); pr != "" {
			refs = append(refs, pr)
		}
	}
	keys, workspace := linearTeams(ctx)
	var out []string
	add := func(u string) {
		if u != "" && !containsStr(out, u) {
			out = append(out, u)
		}
	}
	for _, r := range refs {
		kind, v, _ := strings.Cut(r, ":")
		switch kind {
		case "pull":
			o, n, _ := strings.Cut(v, "#")
			add("https://github.com/" + o + "/pull/" + n)
		case "issue":
			o, n, _ := strings.Cut(v, "#")
			add("https://github.com/" + o + "/issues/" + n)
		case "run":
			parts := strings.Split(v, "/")
			add(fmt.Sprintf("https://github.com/%s/%s/actions/runs/%s", parts[0], parts[1], parts[2]))
		case "ref":
			add(githubRef(ctx, v))
		case "pr":
			if repo := cwdRepo(ctx, cwd); repo != "" {
				add(githubRef(ctx, repo+"#"+v)) // only if it's there: "PR #1014" may be another repo's
			}
		case "ticket", "marshal":
			team, _, _ := strings.Cut(v, "-")
			if !keys[team] {
				continue // UTF-8, SHA-256…: not a ticket
			}
			if kind == "ticket" && workspace != "" {
				add("https://linear.app/" + workspace + "/issue/" + v)
			}
			for host, org := range marshals {
				if kind == "marshal" || marshalHas(ctx, org, v) {
					add("https://" + host + "/integrations/" + v)
				}
			}
		}
		if len(out) == 8 {
			break
		}
	}
	return out
}

func containsStr(list []string, s string) bool {
	for _, x := range list {
		if x == s {
			return true
		}
	}
	return false
}

func isDefaultBranch(b string) bool {
	switch b {
	case "main", "master", "stable", "staging", "develop", "dev", "cedana", "criu-dev":
		return true
	}
	return false
}

// Remembered answers: a repo's owner never changes, nor whether #N is a PR
var lookups = struct {
	sync.Mutex
	m  map[string]string
	at map[string]time.Time
}{m: map[string]string{}, at: map[string]time.Time{}}

// lookup memoizes f for ttl (0: forever), errors included as "".
func lookup(key string, ttl time.Duration, f func() string) string {
	lookups.Lock()
	v, ok := lookups.m[key]
	at := lookups.at[key]
	lookups.Unlock()
	if ok && (ttl == 0 || time.Since(at) < ttl) {
		return v
	}
	v = f()
	lookups.Lock()
	lookups.m[key], lookups.at[key] = v, time.Now()
	lookups.Unlock()
	return v
}

func ghOut(ctx context.Context, dir string, args ...string) string {
	cmd := exec.CommandContext(ctx, "gh", args...)
	cmd.Dir = dir
	out, err := cmd.Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

// branchPull is the open (or latest) PR of a checkout's branch, as a pull: reference.
func branchPull(ctx context.Context, cwd, branch string) string {
	return lookup("branch-pr\x00"+cwd+"\x00"+branch, 5*time.Minute, func() string {
		u := ghOut(ctx, cwd, "pr", "view", branch, "--json", "url", "-q", ".url")
		if m := refGithub.FindStringSubmatch(u); m != nil && m[3] == "pull" {
			return "pull:" + m[1] + "/" + m[2] + "#" + m[4]
		}
		return ""
	})
}

// cwdRepo is the checkout's GitHub repo, owner/name.
func cwdRepo(ctx context.Context, cwd string) string {
	return lookup("repo\x00"+cwd, 0, func() string {
		return ghOut(ctx, cwd, "repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner")
	})
}

// githubRef turns "owner/repo#N" or "repo#N" (a repo of yours, or of an org you're in) into
// its PR or issue link.
func githubRef(ctx context.Context, v string) string {
	return lookup("ref\x00"+v, 6*time.Hour, func() string {
		repo, n, _ := strings.Cut(v, "#")
		if name := repo; !strings.Contains(repo, "/") {
			all, err := githubRepos()
			if err != nil {
				return ""
			}
			repo = ""
			for _, r := range all { // newest push first: the likeliest of two same names
				if strings.EqualFold(r.Name[strings.Index(r.Name, "/")+1:], name) {
					repo = r.Name
					break
				}
			}
			if repo == "" {
				return ""
			}
		}
		pull := ghOut(ctx, "", "api", fmt.Sprintf("repos/%s/issues/%s", repo, n), "-q", ".pull_request.url // \"\"")
		if pull == "" && ghOut(ctx, "", "api", fmt.Sprintf("repos/%s/issues/%s", repo, n), "-q", ".number") == "" {
			return "" // no such issue: "#1" in prose that isn't a reference
		}
		if pull != "" {
			return "https://github.com/" + repo + "/pull/" + n
		}
		return "https://github.com/" + repo + "/issues/" + n
	})
}

// marshalHas: marshal names an integration after its ticket, and only tickets with PRs in
// its org have one.
func marshalHas(ctx context.Context, org, ticket string) bool {
	return lookup("marshal\x00"+org+"\x00"+ticket, 10*time.Minute, func() string {
		return ghOut(ctx, "", "search", "prs", ticket, "--owner", org, "--match", "title", "--json", "url", "-q", ".[0].url")
	}) != ""
}

// linearTeams: the workspace's team keys (so CED-2654 is a ticket, UTF-8 isn't) and its URL
// name, read once an hour with LINEAR_API_KEY.
var linear struct {
	sync.Mutex
	at        time.Time
	keys      map[string]bool
	workspace string
}

func linearTeams(ctx context.Context) (map[string]bool, string) {
	linear.Lock()
	defer linear.Unlock()
	if linear.keys != nil && time.Since(linear.at) < time.Hour {
		return linear.keys, linear.workspace
	}
	key := ""
	for _, kv := range zshEnv("LINEAR_API_KEY") {
		if v, ok := strings.CutPrefix(kv, "LINEAR_API_KEY="); ok {
			key = v
		}
	}
	if key == "" {
		return map[string]bool{}, ""
	}
	q, _ := json.Marshal(map[string]string{"query": `{ teams(first: 100) { nodes { key } } organization { urlKey } }`})
	req, _ := http.NewRequestWithContext(ctx, "POST", "https://api.linear.app/graphql", bytes.NewReader(q))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", key)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return map[string]bool{}, linear.workspace
	}
	defer resp.Body.Close()
	var out struct {
		Data struct {
			Teams        struct{ Nodes []struct{ Key string } }
			Organization struct{ URLKey string }
		}
	}
	if json.NewDecoder(resp.Body).Decode(&out) != nil || len(out.Data.Teams.Nodes) == 0 {
		return map[string]bool{}, linear.workspace
	}
	linear.keys = map[string]bool{}
	for _, t := range out.Data.Teams.Nodes {
		linear.keys[t.Key] = true
	}
	linear.workspace, linear.at = out.Data.Organization.URLKey, time.Now()
	return linear.keys, linear.workspace
}
