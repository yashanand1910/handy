package main

import (
	"cmp"
	"crypto/rand"
	"crypto/sha256"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

// The model gateway, an optional feature: LiteLLM on 127.0.0.1:7788, which Claude Code then
// uses for every model (gateway/config.yaml). `agentd gateway on` installs it as a service of
// its own, `gateway run` is that service, `gateway off` takes it out; `agentd setup` (so
// Update too) keeps it current while config.json has "gateway": true.

const gatewayLiteLLM = "1.113.4" // pinned: the config relies on this version's behavior

//go:embed gateway/config.yaml
var gatewayConfig []byte

var (
	gatewayPort     = cmp.Or(os.Getenv("GATEWAY_PORT"), "7788") // another, to try it beside a live one
	gatewayURL      = "http://127.0.0.1:" + gatewayPort
	gatewayVenv     = filepath.Join(home, ".local/share/gateway")
	gatewayDir      = filepath.Join(home, ".config/gateway")
	gatewayUnit     = filepath.Join(home, ".config/systemd/user/gateway.service")
	claudeSettings  = filepath.Join(home, ".claude/settings.json")
	errForeignProxy = errors.New("ANTHROPIC_BASE_URL in ~/.claude/settings.json is already set to something else: remove it to use agentd's gateway")
)

func runGateway(args []string) error {
	switch strings.Join(args, " ") {
	case "on":
		if err := setGatewaySetting(true); err != nil {
			return err
		}
		return reloadAfter(installGateway())
	case "off":
		if err := setGatewaySetting(false); err != nil {
			return err
		}
		return reloadAfter(removeGateway())
	case "run":
		return execGateway()
	}
	return errors.New("usage: agentd gateway on|off|run")
}

// reloadAfter restarts a running agentd, so its setup and model list follow at once
// (hosted sessions survive).
func reloadAfter(err error) error {
	if err == nil && readFile(unitPath) != "" {
		err = systemctl("try-restart", "agentd")
	}
	return err
}

// setGatewaySetting writes "gateway" into config.json, keeping the other keys.
func setGatewaySetting(on bool) error {
	path := filepath.Join(confDir, "config.json")
	m := map[string]any{}
	if b := readFile(path); b != "" {
		if err := json.Unmarshal([]byte(b), &m); err != nil {
			return fmt.Errorf("%s: %w", path, err)
		}
	}
	m["gateway"] = on
	if err := os.MkdirAll(confDir, 0o700); err != nil {
		return err
	}
	return writeJSONFile(path, m)
}

func writeJSONFile(path string, v any) error {
	f, err := os.CreateTemp(filepath.Dir(path), ".agentd-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	enc := json.NewEncoder(f)
	enc.SetEscapeHTML(false) // hooks' commands keep their && and >
	enc.SetIndent("", "  ")
	if err := errors.Join(enc.Encode(v), f.Close()); err != nil {
		return err
	}
	return os.Rename(f.Name(), path)
}

// wireClaude points Claude Code at the gateway (on), or takes that out of its settings. It
// never touches a base URL that isn't the gateway's.
func wireClaude(on bool) error {
	settings := map[string]any{}
	if b := readFile(claudeSettings); b != "" {
		if err := json.Unmarshal([]byte(b), &settings); err != nil {
			return fmt.Errorf("%s: %w", claudeSettings, err)
		}
	}
	env, _ := settings["env"].(map[string]any)
	if env == nil {
		env = map[string]any{}
	}
	if u, _ := env["ANTHROPIC_BASE_URL"].(string); u != "" && u != gatewayURL {
		if on {
			return errForeignProxy
		}
		return nil
	}
	if on {
		env["ANTHROPIC_BASE_URL"] = gatewayURL
		env["ANTHROPIC_CUSTOM_HEADERS"] = "x-litellm-api-key: Bearer " + strings.TrimSpace(readFile(filepath.Join(gatewayDir, "key")))
		env["CLAUDE_CODE_AUTO_MODE_MODEL"] = "handy-classifier"
		// Off by default behind any gateway: tool calls then arrive whole, not as written
		env["CLAUDE_CODE_ENABLE_FINE_GRAINED_TOOL_STREAMING"] = "1"
	} else {
		if env["ANTHROPIC_BASE_URL"] == nil {
			return nil
		}
		delete(env, "ANTHROPIC_BASE_URL")
		delete(env, "ANTHROPIC_CUSTOM_HEADERS")
		delete(env, "CLAUDE_CODE_AUTO_MODE_MODEL")
		delete(env, "CLAUDE_CODE_ENABLE_FINE_GRAINED_TOOL_STREAMING")
	}
	settings["env"] = env
	if err := os.MkdirAll(filepath.Dir(claudeSettings), 0o700); err != nil {
		return err
	}
	return writeJSONFile(claudeSettings, settings)
}

func installGateway() error {
	if err := wireable(); err != nil {
		return err
	}
	if err := os.MkdirAll(gatewayDir, 0o700); err != nil {
		return err
	}
	keyPath := filepath.Join(gatewayDir, "key")
	if readFile(keyPath) == "" {
		b := make([]byte, 24)
		rand.Read(b)
		if err := os.WriteFile(keyPath, []byte("sk-"+hex.EncodeToString(b)+"\n"), 0o600); err != nil {
			return err
		}
	}
	if err := os.WriteFile(filepath.Join(gatewayDir, "config.yaml"), gatewayConfig, 0o600); err != nil {
		return err
	}
	if err := installLiteLLM(); err != nil {
		return err
	}
	bin, _ := os.Executable()
	// what the running gateway was started with: restart only when it changes, since a
	// restart interrupts every session's request in flight
	version, _ := exec.Command(shell(), "-ic", "claude --version").Output()
	sum := sha256.Sum256([]byte(strings.Join(append([]string{gatewayLiteLLM, bin, string(version), string(gatewayConfig),
		readFile(filepath.Join(confDir, "token"))}, zshEnvOnly("OPENROUTER_API_KEY")...), "\x00")))
	running := filepath.Join(gatewayDir, "running")
	changed := readFile(running) != hex.EncodeToString(sum[:])
	if _, err := os.Stat("/run/systemd/system"); err == nil {
		unit := "[Unit]\nDescription=Model gateway for Claude Code (LiteLLM on 127.0.0.1:" + gatewayPort + ")\nAfter=network-online.target\n\n" +
			"[Service]\nExecStart=" + bin + " gateway run\nRestart=always\nRestartSec=2\n\n[Install]\nWantedBy=default.target\n"
		if err := os.MkdirAll(filepath.Dir(gatewayUnit), 0o755); err != nil {
			return err
		}
		if readFile(gatewayUnit) != unit {
			changed = true
			if err := os.WriteFile(gatewayUnit, []byte(unit), 0o644); err != nil {
				return err
			}
			if err := systemctl("daemon-reload"); err != nil {
				return err
			}
		}
		if err := systemctl("enable", "gateway"); err != nil {
			return err
		}
		if changed || systemctl("is-active", "-q", "gateway") != nil {
			if err := systemctl("restart", "gateway"); err != nil {
				return err
			}
		}
		exec.Command("loginctl", "enable-linger", os.Getenv("USER")).Run()
	} else if !gatewayUp(0) {
		return errors.New("no systemd: keep `agentd gateway run` running, then rerun `agentd gateway on`")
	}
	if !gatewayUp(time.Minute) {
		// never leave Claude Code pointing at a gateway that doesn't answer
		return errors.Join(errors.New("the gateway didn't start (journalctl --user -u gateway); Claude Code talks to Anthropic directly"), wireClaude(false))
	}
	if err := os.WriteFile(running, []byte(hex.EncodeToString(sum[:])), 0o600); err != nil {
		return err
	}
	if err := wireClaude(true); err != nil {
		return err
	}
	fmt.Println("Model gateway: on (" + gatewayURL + ")")
	return nil
}

// wireable reports, before installing anything, that Claude Code's settings are free to use.
func wireable() error {
	var s struct {
		Env map[string]string `json:"env"`
	}
	json.Unmarshal([]byte(readFile(claudeSettings)), &s)
	if u := s.Env["ANTHROPIC_BASE_URL"]; u != "" && u != gatewayURL {
		return errForeignProxy
	}
	return nil
}

// zshEnvOnly is the variables with this prefix that your shell's setup exports.
func zshEnvOnly(prefix string) []string {
	var out []string
	for _, kv := range zshEnv(prefix) {
		if strings.HasPrefix(kv, prefix) {
			out = append(out, kv)
		}
	}
	return out
}

func installLiteLLM() error {
	python := filepath.Join(gatewayVenv, "bin/python")
	package_ := "litellm[proxy]==" + gatewayLiteLLM
	uv, _ := exec.LookPath("uv")
	if uv == "" && isFile(filepath.Join(home, ".local/bin/uv")) {
		uv = filepath.Join(home, ".local/bin/uv")
	}
	var cmds [][]string
	if _, err := os.Stat(python); err != nil {
		if uv != "" {
			cmds = append(cmds, []string{uv, "venv", "--python", "3.12", gatewayVenv})
		} else {
			cmds = append(cmds, []string{"python3", "-m", "venv", gatewayVenv})
		}
	}
	if uv != "" {
		cmds = append(cmds, []string{uv, "pip", "install", "-q", "--python", python, package_})
	} else {
		cmds = append(cmds, []string{python, "-m", "pip", "install", "-q", package_})
	}
	for _, c := range cmds {
		if out, err := exec.Command(c[0], c[1:]...).CombinedOutput(); err != nil {
			return fmt.Errorf("installing LiteLLM needs uv or python3 with venv: %s: %w: %s", strings.Join(c, " "), err, shorten(string(out), 600))
		}
	}
	return nil
}

func gatewayUp(wait time.Duration) bool {
	c := http.Client{Timeout: 2 * time.Second}
	for deadline := time.Now().Add(wait); ; time.Sleep(time.Second) {
		if r, err := c.Get(gatewayURL + "/health/liveliness"); err == nil {
			r.Body.Close()
			if r.StatusCode == http.StatusOK {
				return true
			}
		}
		if !time.Now().Before(deadline) {
			return false
		}
	}
}

// execGateway becomes LiteLLM.
func execGateway() error {
	env := []string{}
	// Started from a Claude Code shell, it would inherit the gateway itself as Anthropic's address
	for _, kv := range os.Environ() {
		k, _, _ := strings.Cut(kv, "=")
		switch k {
		case "ANTHROPIC_BASE_URL", "ANTHROPIC_CUSTOM_HEADERS", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN":
		default:
			env = append(env, kv)
		}
	}
	env = append(env, zshEnvOnly("OPENROUTER_API_KEY")...)
	// LiteLLM can't pass the caller's User-Agent on, so it sends Claude Code's as of this start
	version, _ := exec.Command(shell(), "-ic", "claude --version").Output()
	v, _, _ := strings.Cut(strings.TrimSpace(string(version)), " ")
	env = append(env,
		// agentd's token: ChatGPT requests go through agentd, which holds the sign-in
		"AGENTD_TOKEN="+strings.TrimSpace(readFile(filepath.Join(confDir, "token"))),
		// a key of its own, which Claude Code sends (wireClaude)
		"LITELLM_MASTER_KEY="+strings.TrimSpace(readFile(filepath.Join(gatewayDir, "key"))),
		"LITELLM_USER_AGENT=claude-cli/"+v+" (external, sdk-cli)")
	bin := filepath.Join(gatewayVenv, "bin/litellm")
	return syscall.Exec(bin, []string{bin, "--config", filepath.Join(gatewayDir, "config.yaml"), "--host", "127.0.0.1", "--port", gatewayPort}, env)
}

func removeGateway() error {
	if err := wireClaude(false); err != nil {
		return err
	}
	if readFile(gatewayUnit) != "" {
		if err := systemctl("disable", "--now", "gateway"); err != nil {
			fmt.Println("Warning: " + err.Error())
		}
		if err := os.Remove(gatewayUnit); err != nil {
			return err
		}
		systemctl("daemon-reload")
	}
	os.Remove(filepath.Join(gatewayDir, "running"))
	fmt.Println("Model gateway: off (kept " + gatewayDir + " and " + gatewayVenv + ")")
	return nil
}

// gatewayOn: Claude Code is wired to a gateway, agentd's or your own.
func gatewayOn() bool { return len(gatewayEnv()) > 0 }
