package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/mdp/qrterminal/v3"
)

// Suggestion is something off on this machine, and how to turn it on. The app and
// handy.nvim show them where the feature would be.
type Suggestion struct {
	ID     string `json:"id"`
	Title  string `json:"title"`
	Detail string `json:"detail"`
	Fix    string `json:"fix"` // a command to run on this machine, "" when it's more than one
}

type Setup struct {
	Features    map[string]bool `json:"features"`
	Suggestions []Suggestion    `json:"suggestions"`
}

const docs = "https://handy.yashanand.dev/docs/"

var githubReady ttl[bool]

func (d *daemon) setup() Setup {
	// The service's PATH may lack ~/.local/bin, where installers put claude
	has := func(bin string) bool {
		_, err := exec.LookPath(bin)
		_, local := os.Stat(filepath.Join(home, ".local/bin", bin))
		return err == nil || local == nil
	}
	hooks := bytes.Contains([]byte(readFile(filepath.Join(home, ".claude/settings.json"))), []byte(" hook"))
	f := map[string]bool{
		"claude":   has("claude"),
		"hooks":    hooks,
		"jump":     has("tmux"),
		"push":     d.apns != nil && (d.apns.relay == "" || relayProof.Load() != nil && relayProof.Load().(string) != ""),
		"machines": settings.Domain != "",
		"spawn":    settings.canSpawn(),
		"update":   settings.canUpdate(),
		"github": has("gh") && githubReady.get(30*time.Second, func() bool {
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			return exec.CommandContext(ctx, "gh", "auth", "status").Run() == nil
		}),
	}
	s := []Suggestion{}
	add := func(id, title, detail, fix string) {
		if !f[id] {
			s = append(s, Suggestion{id, title, detail, fix})
		}
	}
	add("claude", "Install Claude Code", "agentd runs your sessions with the claude CLI.",
		"curl -fsSL https://claude.ai/install.sh | bash")
	add("hooks", "Find sessions started in a terminal",
		"Claude Code hooks tell agentd about sessions you start yourself, not just the ones it hosts.",
		"agentd install-hooks")
	add("jump", "Jump into a session's terminal", "Jump in opens a session in tmux; install tmux.", "")
	add("push", "Notifications and Live Activities",
		"Alerts when a session finishes or needs you: open Handy once (with notifications allowed) so it can register.", "")
	add("github", "Start sessions in your GitHub repos",
		"New session lists and clones your repos with the GitHub CLI.", "gh auth login")
	add("machines", "See all your machines",
		"Give each machine a Cloudflare tunnel named handy-<name> and set \"domain\" in ~/.config/agentd/config.json. See "+docs+"machines", "")
	add("spawn", "Spawn machines on EC2",
		"Set \"spawn\" in ~/.config/agentd/config.json (key pair and bootstrap script). See "+docs+"spawn", "")
	add("update", "Update this machine from the app",
		"Set \"dotfiles\" in ~/.config/agentd/config.json to a checkout with an ./update script. See "+docs+"update", "")
	return Setup{f, s}
}

func (d *daemon) handleSetup(w http.ResponseWriter, r *http.Request) { writeJSON(w, d.setup()) }

// runSetup is `agentd setup [url]`: the token, the hooks, a user service where there's
// systemd, and a code to pair the app. url is where the app reaches this machine.
func runSetup(args []string) error {
	if err := os.MkdirAll(confDir, 0o700); err != nil {
		return err
	}
	tokenPath := filepath.Join(confDir, "token")
	token := strings.TrimSpace(readFile(tokenPath))
	if token == "" {
		b := make([]byte, 24)
		rand.Read(b)
		token = hex.EncodeToString(b)
		if err := os.WriteFile(tokenPath, []byte(token+"\n"), 0o600); err != nil {
			return err
		}
		fmt.Println("Token: " + tokenPath)
	}
	bin, _ := os.Executable()
	if err := os.MkdirAll(filepath.Join(home, ".claude"), 0o700); err != nil {
		return err
	}
	if err := installHooks(bin); err != nil {
		return err
	}
	fmt.Println("Claude Code hooks: installed")

	if _, err := os.Stat("/run/systemd/system"); err == nil {
		unit := filepath.Join(home, ".config/systemd/user/agentd.service")
		if readFile(unit) == "" {
			if err := os.MkdirAll(filepath.Dir(unit), 0o755); err != nil {
				return err
			}
			if err := os.WriteFile(unit, []byte("[Unit]\nDescription=agentd: coding agents for Handy\n\n[Service]\nExecStart="+bin+
				"\nKillMode=process\nRestart=always\nRestartSec=3\n\n[Install]\nWantedBy=default.target\n"), 0o644); err != nil {
				return err
			}
			if out, err := exec.Command("systemctl", "--user", "daemon-reload").CombinedOutput(); err != nil {
				return fmt.Errorf("systemctl daemon-reload: %w: %s", err, out)
			}
		}
		if out, err := exec.Command("systemctl", "--user", "enable", "--now", "agentd").CombinedOutput(); err != nil {
			return fmt.Errorf("systemctl enable --now agentd: %w: %s", err, out)
		}
		fmt.Println("Service: agentd (systemctl --user status agentd); run `loginctl enable-linger` to keep it up after logout")
	} else {
		fmt.Println("No systemd: start `agentd` yourself (it listens on 127.0.0.1:7787)")
	}

	base := ""
	if len(args) > 0 {
		base = strings.TrimRight(args[0], "/")
	}
	if base == "" {
		fmt.Println("\nagentd listens on 127.0.0.1:7787 only. Make it reachable from your phone (Tailscale serve,")
		fmt.Println("or a Cloudflare tunnel: see " + docs + "reach), then pair with: agentd setup <url>")
		return nil
	}
	link := "handy://pair?" + url.Values{"url": {base}, "token": {token}}.Encode()
	fmt.Println("\nScan with your iPhone's camera to pair Handy:")
	qrterminal.GenerateHalfBlock(link, qrterminal.L, os.Stdout)
	fmt.Println("Or in the app: Enter URL and token, URL " + base + ", token in " + tokenPath)
	return nil
}
