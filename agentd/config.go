package main

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
)

// ConfigStatus is how this machine's dotfiles stand against origin: commits it hasn't pulled
// (behind), commits and files it hasn't pushed (ahead, changed), and whether ./update
// has run since it pulled another machine's commits (unapplied). All zero: in sync.
type ConfigStatus struct {
	Behind    int  `json:"behind"`
	Ahead     int  `json:"ahead"`
	Changed   int  `json:"changed"`
	Unapplied bool `json:"unapplied"`
}

var (
	configCache ttl[ConfigStatus]
	appliedAt   atomic.Int64 // appliedPath's mtime at the last look
	// ./update writes the commit it applied here when it finishes
	appliedPath = filepath.Join(home, ".local/state/dotfiles/applied")
)

// configState is nil without a dotfiles checkout: there's nothing to be behind.
func configState() *ConfigStatus {
	if !settings.hasScript("update") {
		return nil
	}
	// fetchLoop expires it too; an ./update that finishes does at once
	if st, err := os.Stat(appliedPath); err == nil && appliedAt.Swap(st.ModTime().UnixNano()) != st.ModTime().UnixNano() {
		configCache.expire()
	}
	c := configCache.get(time.Minute, readConfig)
	return &c
}

func readConfig() ConfigStatus {
	git := func(args ...string) string {
		out, _ := exec.Command("git", append([]string{"-C", settings.Dotfiles}, args...)...).Output()
		return strings.TrimSpace(string(out))
	}
	count := func(spec string) int { n, _ := strconv.Atoi(git("rev-list", "--count", spec)); return n }
	var c ConfigStatus
	c.Behind, c.Ahead = count("HEAD..@{u}"), count("@{u}..HEAD")
	if s := git("status", "--porcelain"); s != "" {
		c.Changed = len(strings.Split(s, "\n"))
	}
	// No record yet (./update hasn't run since it started writing one): don't cry wolf
	if b, err := os.ReadFile(appliedPath); err == nil {
		c.Unapplied = pulledSince(git, strings.TrimSpace(string(b)))
	}
	return c
}

// pulledSince reports whether HEAD has a commit since applied that another machine made:
// one that reached the upstream ref by a fetch, not by a push from here. Commits made on this
// machine are already live (the dotfiles are symlinked), so they don't need ./update.
func pulledSince(git func(...string) string, applied string) bool {
	if applied == git("rev-parse", "HEAD") {
		return false
	}
	pending := map[string]bool{}
	for _, h := range strings.Fields(git("rev-list", applied+"..HEAD")) {
		pending[h] = true
	}
	for _, h := range strings.Fields(git("rev-list", "@{u}..HEAD")) {
		delete(pending, h) // not pushed yet: made here
	}
	// Newest first: each commit belongs to the first entry whose move took the ref past it
	entries := strings.Split(git("reflog", "show", "--format=%H %gs", "@{u}"), "\n")
	for i := 0; i+1 < len(entries) && len(pending) > 0; i++ {
		to, how, _ := strings.Cut(entries[i], " ")
		from, _, _ := strings.Cut(entries[i+1], " ")
		for _, h := range strings.Fields(git("rev-list", from+".."+to)) {
			if pending[h] {
				if how != "update by push" {
					return true
				}
				delete(pending, h)
			}
		}
	}
	return false // what's left predates the reflog
}

// fetchLoop keeps origin's refs fresh, so Behind counts what's been pushed since.
func fetchLoop() {
	for settings.hasScript("update") {
		ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
		cmd := exec.CommandContext(ctx, "git", "-C", settings.Dotfiles, "fetch", "--quiet")
		cmd.Env = append(os.Environ(), "GIT_TERMINAL_PROMPT=0")
		cmd.Run()
		cancel()
		configCache.expire()
		time.Sleep(5 * time.Minute)
	}
}
