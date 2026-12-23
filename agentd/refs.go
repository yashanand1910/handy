package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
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

var (
	segments = regexp.MustCompile(`\n|&&|\|\||;|\|`)
	// A command that acts on a PR, issue, ticket or branch (reading one doesn't count: a
	// session looks things up for all sorts of reasons)
	acting     = regexp.MustCompile(`^(?:\w+=\S+\s+)*(?:gh\s+(?:pr|issue)\s+(?:create|merge|edit|comment|review|ready|close|reopen)|git\s+(?:-C\s+\S+\s+)?(?:commit|checkout\s+-b|switch\s+-c|worktree\s+add|push))\b`)
	heredoc    = regexp.MustCompile(`<<-?\s*['"]?(\w+)['"]?`)
	creating   = regexp.MustCompile(`\bgh\s+(?:pr|issue)\s+create\b`)
	anyTicket  = regexp.MustCompile(`(?i)\b([a-z][a-z0-9]{1,6}-\d{1,6})\b`) // branch names are lower case
	ghNumbered = regexp.MustCompile(`^gh\s+(pr|issue)\s+\w+\s+(\d+)\b`)
	ghRepoFlag = regexp.MustCompile(`(?:-R|--repo)[\s=]+([\w.-]+/[\w.-]+)`)
)

// actedOn lists what a shell command acts on: tickets, PRs and issues in gh pr/issue writes,
// commit messages and branch names it creates or pushes, and tickets it reads or writes
// through Linear's API. creates: it's gh pr/issue create, whose output names what it made.
func actedOn(command string) (refs []string, creates bool) {
	// A heredoc that's a commit message or PR body (git commit -m "$(cat <<'EOF' …) belongs to
	// its command; any other (a file being written, a script) is data, not something done
	var kept []string
	lines := strings.Split(command, "\n")
	for i := 0; i < len(lines); i++ {
		kept = append(kept, lines[i])
		m := heredoc.FindStringSubmatchIndex(lines[i])
		if m == nil {
			continue
		}
		head, term := lines[i][:m[0]], lines[i][m[2]:m[3]]
		acts := acting.MatchString(strings.TrimSpace(head[strings.LastIndexAny(head, "&;|")+1:]))
		for i++; i < len(lines) && strings.TrimSpace(lines[i]) != term; i++ {
			if acts {
				refs = append(refs, writtenRefs(lines[i])...)
			}
		}
	}
	text := strings.Join(kept, "\n")
	if strings.Contains(text, "api.linear.app") {
		for _, t := range refTicket.FindAllStringSubmatch(text, -1) {
			refs = append(refs, "ticket:"+t[1])
		}
	}
	for _, seg := range segments.Split(text, -1) {
		seg = strings.TrimSpace(seg)
		if !acting.MatchString(seg) {
			continue
		}
		creates = creates || creating.MatchString(seg)
		refs = append(refs, findRefs(seg, true)...)
		for _, m := range anyTicket.FindAllStringSubmatch(refGithub.ReplaceAllString(seg, ""), -1) {
			refs = append(refs, "ticket:"+strings.ToUpper(m[1]))
		}
		if m := ghNumbered.FindStringSubmatch(seg); m != nil {
			kind := map[string]string{"pr": "pull", "issue": "issue"}[m[1]]
			if r := ghRepoFlag.FindStringSubmatch(seg); r != nil {
				refs = append(refs, kind+":"+r[1]+"#"+m[2])
			} else if kind == "pull" {
				refs = append(refs, "pr:"+m[2])
			}
		}
	}
	return refs, creates
}

// writtenRefs: the references in a line of a commit message or PR body.
func writtenRefs(line string) []string {
	refs := findRefs(line, true)
	body := refGithub.ReplaceAllString(line, "")
	for _, t := range refTicket.FindAllStringSubmatch(body, -1) {
		refs = append(refs, "ticket:"+t[1])
	}
	for _, r := range refRepoNum.FindAllStringSubmatch(body, -1) {
		refs = append(refs, "ref:"+r[1]+"#"+r[2])
	}
	return refs
}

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
func sessionLinks(id, cwd, title string, refs []string) []string {
	branch := gitBranch(cwd)
	key := cwd + "\x00" + branch + "\x00" + title + "\x00" + strings.Join(refs, " ")
	refsResolved.Lock()
	defer refsResolved.Unlock()
	links, ok := refsResolved.links[key]
	if (!ok || time.Since(refsResolved.at[key]) > 5*time.Minute) && !refsResolved.pending[key] {
		refsResolved.pending[key] = true
		go func() {
			out := resolveRefs(cwd, branch, title, refs)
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

// candidate is a link a session's references resolve to, with what ranks it in its stack.
type candidate struct {
	url, site string // site: linear, github or marshal, one stack each in the app
	ticket    string // a Linear ticket's or marshal integration's id
	order     int    // of mention, 0 the newest; the branch's come last
	branch    bool   // what the session's branch is about
	named     bool   // the session's title names it ("CED-2711 Token Factory docs")
	you       bool   // you mentioned it, not only Claude or a command
	live      bool   // not merged, closed, done or cancelled
}

// stacks is the app's order: one stack per site, always in the same place.
var stacks = []string{"linear", "github", "marshal"}

// resolveRefs turns a session's references into its main links: stack by stack (Linear,
// GitHub, marshal), each with its main one first. The main one is what the branch is about,
// else what the session's title names, else the live ones before the finished, what you mentioned before what only Claude did,
// then the newest. The marshal stack follows Linear's: the main ticket's integration leads.
// GitHub is for what marshal doesn't cover: an integrated PR shows as its integration.
func resolveRefs(cwd, branch, title string, refs []string) []string {
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	var fromBranch []string
	for _, m := range anyTicket.FindAllStringSubmatch(title, -1) { // "Ced-2711 Token Factory docs"
		fromBranch = append(fromBranch, "ticket:"+strings.ToUpper(m[1]))
	}
	if m := branchKey.FindStringSubmatch(branch); m != nil {
		fromBranch = append(fromBranch, "ticket:"+strings.ToUpper(m[1]))
	}
	if branch != "" && !isDefaultBranch(branch) {
		if pr := branchPull(ctx, cwd, branch); pr != "" {
			fromBranch = append(fromBranch, pr)
		}
	}
	keys, workspace := linearTeams(ctx)
	var cands []candidate
	index := map[string]int{}
	add := func(c candidate) {
		if c.url == "" {
			return
		}
		c.named = c.ticket != "" && strings.Contains(strings.ToUpper(title), c.ticket)
		if i, ok := index[c.url]; ok { // mentioned again (or the branch's): it gains, keeps its place
			cands[i].you = cands[i].you || c.you
			cands[i].branch = cands[i].branch || c.branch
			return
		}
		index[c.url] = len(cands)
		cands = append(cands, c)
	}
	addTicket := func(v string, marshalLink bool, c candidate) {
		team, _, _ := strings.Cut(v, "-")
		if !keys[team] {
			return // UTF-8, SHA-256…: not a ticket
		}
		c.ticket = v
		if !marshalLink && workspace != "" {
			c.url, c.site = "https://linear.app/"+workspace+"/issue/"+v, "linear"
			add(c)
		}
		for host, org := range marshals {
			if marshalLink || marshalHas(ctx, org, v) {
				c.url, c.site = "https://"+host+"/integrations/"+v, "marshal"
				add(c)
			}
		}
	}
	for i, r := range append(append([]string(nil), refs...), fromBranch...) {
		you := strings.HasPrefix(r, "+")
		kind, v, _ := strings.Cut(strings.TrimPrefix(r, "+"), ":")
		gh := candidate{site: "github", order: i, you: you, branch: i >= len(refs)}
		switch kind {
		case "pull":
			o, n, _ := strings.Cut(v, "#")
			gh.url = "https://github.com/" + o + "/pull/" + n
		case "issue":
			o, n, _ := strings.Cut(v, "#")
			gh.url = "https://github.com/" + o + "/issues/" + n
		case "run":
			parts := strings.Split(v, "/")
			gh.url = fmt.Sprintf("https://github.com/%s/%s/actions/runs/%s", parts[0], parts[1], parts[2])
		case "ref":
			gh.url = githubRef(ctx, v)
		case "pr":
			if repo := cwdRepo(ctx, cwd); repo != "" {
				gh.url = githubRef(ctx, repo+"#"+v) // only if it's there: "PR #1014" may be another repo's
			}
		case "ticket", "marshal":
			addTicket(v, kind == "marshal", candidate{order: i, you: you, branch: gh.branch})
		}
		// A PR marshal integrates shows as its ticket's integration, not beside it
		if t := integratedPull(ctx, gh.url, keys); t != "" {
			addTicket(t, false, candidate{order: i, you: you, branch: gh.branch})
			continue
		}
		add(gh)
	}

	// Marshal tracks its repos' runs too: with an integration to show, they're left out
	for _, c := range cands {
		if c.site == "marshal" {
			cands = slices.DeleteFunc(cands, func(c candidate) bool {
				return marshalRepo(c.url) != "" && strings.Contains(c.url, "/actions/runs/")
			})
			break
		}
	}

	var out []string
	mainTicket := ""
	for _, site := range stacks {
		var stack []candidate
		for _, c := range cands {
			if c.site == site {
				stack = append(stack, c)
			}
		}
		// The branch's first, then the newest: only these few are looked up and kept
		sort.SliceStable(stack, func(i, j int) bool { return stack[i].branch && !stack[j].branch })
		stack = stack[:min(len(stack), 5)]
		for i := range stack {
			stack[i].live = true
			if site != "marshal" { // its order follows Linear's
				if u, err := url.Parse(stack[i].url); err == nil {
					if info, err := cachedLink(ctx, u); err == nil {
						stack[i].live = !finished(info)
					}
				}
			}
		}
		sort.SliceStable(stack, func(i, j int) bool {
			a, b := stack[i], stack[j]
			if site == "marshal" && mainTicket != "" && (a.ticket == mainTicket) != (b.ticket == mainTicket) {
				return a.ticket == mainTicket
			}
			if a.branch != b.branch {
				return a.branch
			}
			if a.named != b.named {
				return a.named
			}
			if a.live != b.live {
				return a.live
			}
			if a.you != b.you {
				return a.you
			}
			return a.order < b.order
		})
		if site == "linear" && len(stack) > 0 {
			mainTicket = stack[0].ticket
		}
		for _, c := range stack {
			out = append(out, c.url)
		}
	}
	return out
}

// finished: merged, closed, done or cancelled. Nothing more to watch.
func finished(i LinkInfo) bool {
	switch i.State {
	case "Closed", "Not planned", "Canceled", "Cancelled", "Duplicate":
		return true
	}
	return i.Tone == "done"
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

// marshalRepo is the org of a GitHub link in an org marshal integrates, "" otherwise.
func marshalRepo(link string) string {
	for _, org := range marshals {
		if strings.HasPrefix(link, "https://github.com/"+org+"/") {
			return org
		}
	}
	return ""
}

// integratedPull is the ticket of a PR that's in a marshal integration ("CED-2654: …"), ""
// for any other link: that one keeps its GitHub link.
func integratedPull(ctx context.Context, link string, keys map[string]bool) string {
	org := marshalRepo(link)
	if org == "" || !strings.Contains(link, "/pull/") {
		return ""
	}
	title := lookup("title\x00"+link, 10*time.Minute, func() string { return ghOut(ctx, "", "pr", "view", link, "--json", "title", "-q", ".title") })
	for _, m := range anyTicket.FindAllStringSubmatch(title, -1) {
		t := strings.ToUpper(m[1])
		if team, _, _ := strings.Cut(t, "-"); keys[team] && marshalHas(ctx, org, t) {
			return t
		}
	}
	return ""
}

// marshalHas: marshal names an integration after its ticket and posts its progress as the
// "Integration" status on the group's PRs. A ticket whose PRs carry none has no integration
// (PRs from before marshal, or outside it).
func marshalHas(ctx context.Context, org, ticket string) bool {
	return lookup("marshal\x00"+org+"\x00"+ticket, 10*time.Minute, func() string {
		if info, err := marshalInfo(ctx, org, ticket); err == nil && info.State != "" {
			return "yes"
		}
		return ""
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
