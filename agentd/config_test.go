package main

import (
	"os/exec"
	"strings"
	"testing"
)

func TestPulledSince(t *testing.T) {
	dir := t.TempDir()
	run := func(in string, args ...string) string {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"}, args...)...)
		cmd.Dir = in
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, out)
		}
		return strings.TrimSpace(string(out))
	}
	run(dir, "init", "-q", "--bare", "-b", "main", "origin")
	run(dir, "clone", "-q", "origin", "here")
	run(dir, "clone", "-q", "origin", "other")
	here, other := dir+"/here", dir+"/other"
	git := func(args ...string) string {
		out, _ := exec.Command("git", append([]string{"-C", here}, args...)...).Output()
		return strings.TrimSpace(string(out))
	}

	run(here, "commit", "-q", "--allow-empty", "-m", "base")
	run(here, "push", "-q", "-u", "origin", "main")
	applied := git("rev-parse", "HEAD")
	if pulledSince(git, applied) {
		t.Fatal("applied HEAD reads as pulled")
	}

	run(here, "commit", "-q", "--allow-empty", "-m", "made here, not pushed")
	if pulledSince(git, applied) {
		t.Fatal("an unpushed local commit reads as pulled")
	}
	run(here, "push", "-q")
	if pulledSince(git, applied) {
		t.Fatal("a commit pushed from here reads as pulled")
	}

	run(other, "pull", "-q")
	run(other, "commit", "-q", "--allow-empty", "-m", "made elsewhere")
	run(other, "push", "-q")
	run(here, "pull", "-q", "--ff-only")
	if !pulledSince(git, applied) {
		t.Fatal("a commit from another machine doesn't read as pulled")
	}
	if pulledSince(git, git("rev-parse", "HEAD")) {
		t.Fatal("applied after the pull still reads as pulled")
	}
}
