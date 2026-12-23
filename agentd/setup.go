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

var githubReady, claudeLoggedIn ttl[bool]

// loggedIn is whether claude, with your shell's environment as sessions get it, is logged in.
func loggedIn() bool {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, shell(), "-ic", `exec "$@"`, "zsh", claudeBin(), "auth", "status")
	cmd.WaitDelay = time.Second
	return cmd.Run() == nil
}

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
		"jump":     has("tmux") && has("nvim"),
		"push":     d.apns != nil && (d.apns.relay == "" || relayProof.Load() != nil && relayProof.Load().(string) != ""),
		"machines": settings.Domain != "",
		"spawn":    settings.canSpawn(),
		"update":   true,
		"gateway":  gatewayOn(),
		"publish":  settings.hasScript("publish"),
		"github": has("gh") && githubReady.get(30*time.Second, func() bool {
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			return exec.CommandContext(ctx, "gh", "auth", "status").Run() == nil
		}),
	}
	f["login"] = f["claude"] && claudeLoggedIn.get(time.Minute, loggedIn)
	s := []Suggestion{}
	add := func(id, title, detail, fix string) {
		if !f[id] {
			s = append(s, Suggestion{id, title, detail, fix})
		}
	}
	add("claude", "Install Claude Code", "agentd runs your sessions with the claude CLI.",
		"curl -fsSL https://claude.ai/install.sh | bash")
	if f["claude"] {
		add("login", "Log in to Claude Code", "agentd's sessions need Claude Code logged in: run claude, then /login.", "claude")
	}
	add("gateway", "Use models from other labs",
		"GPT on your ChatGPT plan, or any model through OpenRouter, in the same chats. Installs a local model gateway (needs uv, or python3 with venv).",
		"agentd gateway on")
	add("hooks", "Find sessions started in a terminal",
		"Claude Code hooks tell agentd about sessions you start yourself, not just the ones it hosts.",
		"agentd install-hooks")
	add("jump", "Jump into a session's terminal",
		"Jump in opens a session in tmux and Neovim with handy.nvim; install tmux, Neovim and handy.nvim.", "")
	add("push", "Notifications and Live Activities",
		"Alerts when a session finishes or needs you: open Handy once (with notifications allowed) so it can register.", "")
	add("github", "Start sessions in your GitHub repos",
		"New session lists and clones your repos with the GitHub CLI.", "gh auth login")
	add("machines", "See all your machines",
		"Needs Cloudflare tunnels: give each machine a tunnel named handy-<name> and set \"domain\" in ~/.config/agentd/config.json. "+
			"With Tailscale or another setup, pair each machine separately. See "+docs+"machines", "")
	// Advanced: only once you've started setting them up
	if sp := settings.Spawn; sp.KeyName != "" || sp.SSHKey != "" || sp.Bootstrap != "" || sp.NamePrefix != "" {
		add("spawn", "Spawn machines on EC2",
			"Set \"domain\" and \"spawn\" (an EC2 key pair) in ~/.config/agentd/config.json. See "+docs+"spawn", "")
	}
	return Setup{f, s}
}

func (d *daemon) handleSetup(w http.ResponseWriter, r *http.Request) { writeJSON(w, d.setup()) }

// runSetup is `agentd setup [url]`: the token, the hooks, a user service where there's
// systemd, and a code to pair the app. url is where the app reaches this machine.
func runSetup(args []string) error {
	base := ""
	if len(args) > 0 {
		base = strings.TrimRight(args[0], "/")
	}
	if err := checkPairURL(base); err != nil {
		return err
	}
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

	// before agentd (re)starts: it lists other labs' models only once a gateway is wired
	if settings.Gateway {
		if err := installGateway(); err != nil {
			fmt.Println("Warning: " + err.Error())
		}
	}
	if _, err := os.Stat("/run/systemd/system"); err == nil {
		if err := installService(bin); err != nil {
			fmt.Println("Warning: " + err.Error())
			fmt.Println("Start `agentd` yourself (it listens on 127.0.0.1:7787)")
		}
	} else {
		fmt.Println("No systemd: start `agentd` yourself (it listens on 127.0.0.1:7787)")
	}
	fmt.Println("Machine name: " + machineName() + " (change it in " + filepath.Join(confDir, "name") + ")")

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

// checkPairURL rejects a pairing URL the app won't use: it sends the token over https only.
func checkPairURL(base string) error {
	if base != "" && !strings.HasPrefix(base, "https://") {
		return fmt.Errorf("%s: the URL must start with https:// (Handy sends its token over https only)", base)
	}
	return nil
}

var unitPath = filepath.Join(home, ".config/systemd/user/agentd.service")

// installService writes agentd's systemd user unit for bin and starts it, restarting it on a
// rerun so an upgraded binary takes over (hosted sessions survive: KillMode=process).
func installService(bin string) error {
	unit := "[Unit]\nDescription=agentd: coding agents for Handy\n\n[Service]\nExecStart=" + bin +
		"\nKillMode=process\nRestart=always\nRestartSec=3\n\n[Install]\nWantedBy=default.target\n"
	old := readFile(unitPath)
	changed := old != "" && !sameFile(unitExec(old), bin)
	if old == "" || changed {
		if err := os.MkdirAll(filepath.Dir(unitPath), 0o755); err != nil {
			return err
		}
		if err := os.WriteFile(unitPath, []byte(unit), 0o644); err != nil {
			return err
		}
		if err := systemctl("daemon-reload"); err != nil {
			return err
		}
	}
	if err := systemctl("enable", "--now", "agentd"); err != nil {
		return err
	}
	if old != "" { // a rerun, usually after the installer replaced the binary: run the new one
		if err := systemctl("restart", "agentd"); err != nil {
			return err
		}
	}
	fmt.Println("Service: agentd (systemctl --user status agentd)")
	if err := exec.Command("loginctl", "enable-linger", os.Getenv("USER")).Run(); err != nil {
		fmt.Println("Run `loginctl enable-linger` to keep it up after you log out")
	}
	return nil
}

// unitExec is the program a unit's ExecStart runs, with %h expanded.
func unitExec(unit string) string {
	for _, line := range strings.Split(unit, "\n") {
		if v, ok := strings.CutPrefix(strings.TrimSpace(line), "ExecStart="); ok {
			if f := strings.Fields(strings.ReplaceAll(v, "%h", home)); len(f) > 0 {
				return f[0]
			}
		}
	}
	return ""
}

func sameFile(a, b string) bool {
	if a == b {
		return true
	}
	ra, err1 := filepath.EvalSymlinks(a)
	rb, err2 := filepath.EvalSymlinks(b)
	return err1 == nil && err2 == nil && ra == rb
}

func systemctl(args ...string) error {
	if out, err := exec.Command("systemctl", append([]string{"--user"}, args...)...).CombinedOutput(); err != nil {
		return fmt.Errorf("systemctl --user %s: %w: %s", strings.Join(args, " "), err, bytes.TrimSpace(out))
	}
	return nil
}

// runUninstall is `agentd uninstall`: stops and removes the service and the hooks, and
// keeps the token, settings and state.
func runUninstall() error {
	if readFile(unitPath) != "" {
		if err := systemctl("disable", "--now", "agentd"); err != nil {
			fmt.Println("Warning: " + err.Error())
		}
		if err := os.Remove(unitPath); err != nil {
			return err
		}
		systemctl("daemon-reload")
		fmt.Println("Service: removed")
	}
	if readFile(gatewayUnit) != "" {
		if err := removeGateway(); err != nil {
			return err
		}
	}
	bin, _ := os.Executable()
	removed, err := uninstallHooks(bin)
	if err != nil {
		return err
	}
	if removed {
		fmt.Println("Claude Code hooks: removed")
	}
	state := filepath.Join(home, ".local/state/agentd")
	fmt.Println("Kept " + confDir + " (token, name, settings) and " + state + " (state). To delete them too:")
	fmt.Println("  rm -rf " + shellQuote(confDir) + " " + shellQuote(state))
	return nil
}
