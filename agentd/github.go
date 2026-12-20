package main

import (
	"context"
	"encoding/json"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"
)

// GithubRepo is a repository the GitHub account can clone.
type GithubRepo struct {
	Name        string `json:"name"` // owner/repo
	Description string `json:"description"`
	Private     bool   `json:"private"`
	Pushed      int64  `json:"pushed"`
	Path        string `json:"path"` // where it's cloned to here: ~/code/repo for your own, else ~/code/owner/repo
}

// Clone is a clone this agentd is running or that failed (a finished one is in Repos).
type Clone struct {
	Repo  string `json:"repo"`
	Path  string `json:"path"`
	Error string `json:"error,omitempty"`
}

var (
	github struct {
		sync.Mutex
		at    time.Time
		login string
		repos []GithubRepo
	}
	clones   = map[string]*Clone{}
	clonesMu sync.Mutex
	repoName = regexp.MustCompile(`^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$`)
)

// githubRepos lists every repo gh can see, newest push first; cached for 10 minutes.
func githubRepos() ([]GithubRepo, error) {
	github.Lock()
	defer github.Unlock()
	if github.repos != nil && time.Since(github.at) < 10*time.Minute {
		return github.repos, nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	if github.login == "" {
		out, err := exec.CommandContext(ctx, "gh", "api", "user", "-q", ".login").Output()
		if err != nil {
			return nil, err
		}
		github.login = strings.TrimSpace(string(out))
	}
	out, err := exec.CommandContext(ctx, "gh", "api", "--paginate", "--slurp",
		"user/repos?per_page=100&affiliation=owner,collaborator,organization_member").Output()
	if err != nil {
		return nil, err
	}
	var pages [][]struct {
		FullName    string    `json:"full_name"`
		Description string    `json:"description"`
		Private     bool      `json:"private"`
		PushedAt    time.Time `json:"pushed_at"`
	}
	if err := json.Unmarshal(out, &pages); err != nil {
		return nil, err
	}
	repos := []GithubRepo{}
	for _, page := range pages {
		for _, r := range page {
			repos = append(repos, GithubRepo{Name: r.FullName, Description: r.Description, Private: r.Private,
				Pushed: r.PushedAt.Unix(), Path: clonePath(github.login, r.FullName)})
		}
	}
	sort.Slice(repos, func(i, j int) bool { return repos[i].Pushed > repos[j].Pushed })
	github.repos, github.at = repos, time.Now()
	return repos, nil
}

// clonePath: your own repos sit right in ~/code (like dotfiles), others' under their owner.
func clonePath(login, name string) string {
	owner, repo, _ := strings.Cut(name, "/")
	if strings.EqualFold(owner, login) {
		return filepath.Join(home, "code", repo)
	}
	return filepath.Join(home, "code", owner, repo)
}

func (d *daemon) handleGithubRepos(w http.ResponseWriter, r *http.Request) {
	repos, err := githubRepos()
	if err != nil {
		http.Error(w, "gh: "+err.Error(), http.StatusBadGateway)
		return
	}
	writeJSON(w, repos)
}

// handleClone starts cloning a repo into ~/code; it shows in /state's clones while it runs,
// then in repos (or stays in clones with its error).
func (d *daemon) handleClone(w http.ResponseWriter, r *http.Request) {
	body, ok := decode(r)
	name := body["Repo"]
	if !ok || !repoName.MatchString(name) {
		http.Error(w, "need Repo (owner/name)", http.StatusBadRequest)
		return
	}
	repos, err := githubRepos()
	if err != nil {
		http.Error(w, "gh: "+err.Error(), http.StatusBadGateway)
		return
	}
	i := -1
	for j, repo := range repos {
		if strings.EqualFold(repo.Name, name) {
			i = j
		}
	}
	if i < 0 {
		http.Error(w, "no such repo "+name, http.StatusNotFound)
		return
	}
	c := &Clone{Repo: repos[i].Name, Path: repos[i].Path}
	if _, err := os.Stat(c.Path); err == nil {
		http.Error(w, c.Path+" already exists", http.StatusConflict)
		return
	}
	clonesMu.Lock()
	if old := clones[c.Repo]; old != nil && old.Error == "" {
		clonesMu.Unlock()
		http.Error(w, "already cloning "+c.Repo, http.StatusConflict)
		return
	}
	clones[c.Repo] = c
	clonesMu.Unlock()
	go clone(c)
	writeJSON(w, c)
}

func clone(c *Clone) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Minute)
	defer cancel()
	os.MkdirAll(filepath.Dir(c.Path), 0o755)
	cmd := exec.CommandContext(ctx, "gh", "repo", "clone", c.Repo, c.Path)
	cmd.Env = append(os.Environ(), "GIT_TERMINAL_PROMPT=0")
	out, err := cmd.CombinedOutput()
	reposCache.expire()
	clonesMu.Lock()
	defer clonesMu.Unlock()
	if err != nil {
		os.RemoveAll(c.Path) // a half clone would show as a project
		// git's own reason ("fatal: ..."), not gh's "failed to run git" after it
		c.Error = err.Error()
		for _, line := range strings.Split(string(out), "\n") {
			if s, ok := strings.CutPrefix(strings.TrimSpace(line), "fatal: "); ok {
				c.Error = s
			}
		}
		return
	}
	delete(clones, c.Repo)
}

func listClones() []Clone {
	clonesMu.Lock()
	defer clonesMu.Unlock()
	out := []Clone{}
	for _, c := range clones {
		out = append(out, *c)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Repo < out[j].Repo })
	return out
}
