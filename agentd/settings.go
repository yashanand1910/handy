package main

import (
	"cmp"
	"encoding/json"
	"log"
	"os"
	"path/filepath"
	"strings"
)

// Settings are agentd's optional features, from ~/.config/agentd/config.json. Each is off
// until configured; /setup tells the app and handy.nvim what's off and how to turn it on.
//
//	{
//	  "domain": "example.dev",          // machines are Cloudflare tunnels handy-<name>.<domain>
//	  "dotfiles": "~/code/dotfiles",    // a checkout with ./update, run by Update (./publish: Publish images)
//	  "spawn": {                        // new machines on EC2
//	    "keyName": "my-key",            // the EC2 key pair; its private key is sshKey
//	    "sshKey": "~/.ssh/my-key",
//	    "bootstrap": "https://…/bootstrap", // optional: run on a new machine as `bash bootstrap <name>`
//	    "namePrefix": "me-"               // optional: instances are named <prefix><name>
//	  },
//	  "relay": "https://handyrelay.yashanand.dev/push", // push relay, when there's no apns.p8
//	  "gateway": true                   // the model gateway (`agentd gateway on`)
//	}
type Settings struct {
	Domain   string `json:"domain"`
	Dotfiles string `json:"dotfiles"`
	Spawn    struct {
		KeyName    string `json:"keyName"`
		NamePrefix string `json:"namePrefix"` // the instances' Name tag: <prefix><name>
		SSHKey     string `json:"sshKey"`
		Bootstrap  string `json:"bootstrap"`
	} `json:"spawn"`
	Relay   string `json:"relay"`
	Gateway bool   `json:"gateway"` // the model gateway (gateway.go)
}

const (
	defaultRelay     = "https://handyrelay.yashanand.dev/push"
	defaultBootstrap = "https://raw.githubusercontent.com/yashanand1910/handy/main/scripts/spawn"
	installerURL     = "https://handy.yashanand.dev/install"
)

var settings = loadSettings()

func loadSettings() Settings {
	var s Settings
	if b, err := os.ReadFile(filepath.Join(confDir, "config.json")); err == nil {
		if err := json.Unmarshal(b, &s); err != nil {
			log.Printf("config.json: %v (using defaults)", err)
		}
	}
	tilde := func(p string) string {
		if rest, ok := strings.CutPrefix(p, "~/"); ok {
			return filepath.Join(home, rest)
		}
		return p
	}
	s.Dotfiles, s.Spawn.SSHKey = tilde(s.Dotfiles), tilde(s.Spawn.SSHKey)
	if s.Relay == "" {
		s.Relay = defaultRelay
	}
	return s
}

// machineURL is where a machine's agentd answers, "" when machines aren't configured.
func machineURL(name string) string {
	if settings.Domain == "" {
		return ""
	}
	return "https://handy-" + name + "." + settings.Domain
}

// canSpawn: a new machine is found, and known to be up, by its tunnel, so it needs domain.
func (s Settings) canSpawn() bool {
	return s.Domain != "" && s.Spawn.KeyName != "" && s.Spawn.SSHKey != ""
}

func (s Settings) bootstrap() string { return cmp.Or(s.Spawn.Bootstrap, defaultBootstrap) }

// hasScript reports whether the dotfiles checkout has this script.
func (s Settings) hasScript(name string) bool {
	return s.Dotfiles != "" && isFile(filepath.Join(s.Dotfiles, name))
}

// shell is your login shell (from /etc/passwd: a service has no $SHELL), which runs claude
// interactively so it gets what your rc file exports. bash where it can't be found, or
// isn't a POSIX shell (fish and nu can't run `exec "$@"`).
func shell() string {
	return posixShell(loginShell())
}

func loginShell() string {
	u := os.Getenv("USER")
	for _, line := range strings.Split(readFile("/etc/passwd"), "\n") {
		if f := strings.Split(line, ":"); len(f) == 7 && f[0] == u && f[6] != "" {
			return f[6]
		}
	}
	return os.Getenv("SHELL")
}

func posixShell(s string) string {
	switch filepath.Base(s) {
	case "sh", "bash", "zsh", "ksh", "dash", "ash":
		return s
	}
	return "bash"
}

// isFile reports whether p exists and isn't a directory.
func isFile(p string) bool {
	st, err := os.Stat(p)
	return err == nil && !st.IsDir()
}

// shellQuote quotes s for a POSIX shell.
func shellQuote(s string) string { return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'" }
