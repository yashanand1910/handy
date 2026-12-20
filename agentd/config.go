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
// has run since the last pull (unapplied). All zero: in sync.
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

func configState() ConfigStatus {
	if !settings.canUpdate() {
		return ConfigStatus{}
	}
	// fetchLoop expires it too; an ./update that finishes does at once
	if st, err := os.Stat(appliedPath); err == nil && appliedAt.Swap(st.ModTime().UnixNano()) != st.ModTime().UnixNano() {
		configCache.expire()
	}
	return configCache.get(time.Minute, readConfig)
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
		c.Unapplied = strings.TrimSpace(string(b)) != git("rev-parse", "HEAD")
	}
	return c
}

// fetchLoop keeps origin's refs fresh, so Behind counts what's been pushed since.
func fetchLoop() {
	for settings.canUpdate() {
		ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
		cmd := exec.CommandContext(ctx, "git", "-C", settings.Dotfiles, "fetch", "--quiet")
		cmd.Env = append(os.Environ(), "GIT_TERMINAL_PROMPT=0")
		cmd.Run()
		cancel()
		configCache.expire()
		time.Sleep(5 * time.Minute)
	}
}
