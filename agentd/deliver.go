package main

import (
	"errors"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
)

// errHeld means the reply can't go in right now and should wait in the queue.
var errHeld = errors.New("held until the session is free")

// deliver hands a reply to a session that isn't mid-turn, through whatever runs it.
func deliver(a Agent, text string) error {
	switch a.Frontend {
	case "nvim":
		return avanteSend(a.socket, a.ID, text)
	case "terminal":
		return tmuxPaste(a.pane, text)
	default:
		return errHeld // a background turn is finishing; resumed once it exits
	}
}

// tmuxPaste types a reply into claude running in a tmux pane: a bracketed paste (so new
// lines don't submit early), then Enter.
func tmuxPaste(pane, text string) error {
	load := exec.Command("tmux", "load-buffer", "-b", "handy", "-")
	load.Stdin = strings.NewReader(text)
	if out, err := load.CombinedOutput(); err != nil {
		return fmt.Errorf("tmux load-buffer: %v %s", err, out)
	}
	if out, err := exec.Command("tmux", "paste-buffer", "-p", "-d", "-b", "handy", "-t", pane).CombinedOutput(); err != nil {
		return fmt.Errorf("tmux paste-buffer: %v %s", err, out)
	}
	return exec.Command("tmux", "send-keys", "-t", pane, "Enter").Run()
}

// resume runs a turn of a closed session in the background (claude -p --resume), in the
// session's directory. The process shows up as a running session until the turn ends.
func resume(id, text string) error {
	t := readTranscript(id)
	if t.mod.IsZero() {
		return errors.New("no such session on this machine")
	}
	cwd := t.cwd
	if cwd == "" {
		cwd = home
	}
	logf, _ := os.OpenFile(filepath.Join(home, ".local/state/agentd/resume.log"), os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	cmd := exec.Command(claudeBin(), "-p", "--resume", id, "--permission-mode", "auto", "--", text)
	cmd.Dir, cmd.Stdout, cmd.Stderr = cwd, logf, logf
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		return err
	}
	go func() {
		cmd.Wait()
		if logf != nil {
			logf.Close()
		}
	}()
	return nil
}

func claudeBin() string {
	if p, err := exec.LookPath("claude"); err == nil {
		return p
	}
	return filepath.Join(home, ".local/bin/claude")
}

func (d *daemon) handleSend(w http.ResponseWriter, r *http.Request) {
	body, ok := decode(r)
	id, prompt := body["ID"], strings.TrimSpace(body["Prompt"])
	if !ok || id == "" || prompt == "" {
		http.Error(w, "need ID and Prompt", http.StatusBadRequest)
		return
	}
	a, running := d.find(id)
	var err error
	switch {
	case !running:
		err = resume(id, prompt)
	case a.Status != "idle":
		err = errHeld
	default:
		err = deliver(a, prompt)
	}
	if err == errHeld {
		d.mu.Lock()
		d.queue[id] = append(d.queue[id], prompt)
		d.mu.Unlock()
		writeJSON(w, map[string]bool{"queued": true})
		return
	}
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
		return
	}
	writeJSON(w, map[string]bool{"queued": false})
}

// handleStop interrupts the session's turn. Queued replies then go out as usual.
func (d *daemon) handleStop(w http.ResponseWriter, r *http.Request) {
	body, _ := decode(r)
	a, ok := d.find(body["ID"])
	var err error
	switch {
	case !ok:
		err = errors.New("session isn't running")
	case a.Frontend == "nvim":
		err = avanteStop(a.socket)
	case a.Frontend == "terminal":
		err = exec.Command("tmux", "send-keys", "-t", a.pane, "Escape").Run()
	default:
		err = syscall.Kill(a.pid, syscall.SIGINT)
	}
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
	}
}

// handleClose ends a running session. Its transcript stays: replying resumes it.
func (d *daemon) handleClose(w http.ResponseWriter, r *http.Request) {
	body, _ := decode(r)
	a, ok := d.find(body["ID"])
	if !ok {
		return // already closed
	}
	var err error
	if a.Frontend == "nvim" {
		err = runLua(a.socket, closeLua, a.ID)
	} else {
		err = syscall.Kill(a.pid, syscall.SIGTERM)
	}
	d.mu.Lock()
	delete(d.queue, a.ID)
	delete(d.hooks, a.ID)
	d.mu.Unlock()
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
	}
}
