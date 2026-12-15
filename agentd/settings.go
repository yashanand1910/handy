package main

import (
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
//	  "dotfiles": "~/code/dotfiles",    // a checkout with ./update (and ./publish): Update, Publish images
//	  "spawn": {                        // new machines on EC2
//	    "keyName": "my-key",            // the EC2 key pair; its private key is sshKey
//	    "sshKey": "~/.ssh/my-key",
//	    "bootstrap": "https://…/bootstrap" // run on a new machine as `bash bootstrap <name>`
//	  },
//	  "relay": "https://handy.yashanand.dev/push" // push relay, when there's no apns.p8
//	}
type Settings struct {
	Domain   string `json:"domain"`
	Dotfiles string `json:"dotfiles"`
	Spawn    struct {
		KeyName   string `json:"keyName"`
		SSHKey    string `json:"sshKey"`
		Bootstrap string `json:"bootstrap"`
	} `json:"spawn"`
	Relay string `json:"relay"`
}

const defaultRelay = "https://handy.yashanand.dev/push"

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

func (s Settings) canSpawn() bool {
	return s.Spawn.KeyName != "" && s.Spawn.SSHKey != "" && s.Spawn.Bootstrap != ""
}

func (s Settings) canUpdate() bool {
	_, err := os.Stat(filepath.Join(s.Dotfiles, "update"))
	return s.Dotfiles != "" && err == nil
}

// shellQuote quotes s for a POSIX shell.
func shellQuote(s string) string { return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'" }
