package main

import (
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"time"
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

// resume reopens a closed session in a fresh nvim in its directory (see startNvim), loads
// it into avante, and sends the reply there. It returns once nvim is starting; the rest runs
// in the background. If the reply doesn't land, the queue's retry finds the session running
// in that nvim and sends it there, so a retry never opens a second nvim.
func resume(id, text string) error {
	t := readTranscript(id)
	if t.mod.IsZero() {
		return errors.New("no such session on this machine")
	}
	cwd := t.cwd
	if st, err := os.Stat(cwd); cwd == "" || err != nil || !st.IsDir() {
		cwd = home
	}
	started := make(chan error, 1)
	go func() {
		socket, err := startNvim(cwd)
		started <- err
		if err != nil {
			return
		}
		if err := runLua(socket, resumeLua, id, cwd); err != nil {
			log.Printf("resume %s: %v", short(id), err)
			return
		}
		for deadline := time.Now().Add(60 * time.Second); time.Now().Before(deadline); time.Sleep(time.Second) {
			if runLua(socket, loadedLua, id) == nil {
				if err := avanteSend(socket, id, text); err != nil {
					log.Printf("resume %s: send: %v", short(id), err)
				}
				return
			}
		}
		log.Printf("resume %s: avante didn't finish loading the session", short(id))
	}()
	// Wait only for the pane and the nvim command, not for avante
	select {
	case err := <-started:
		return err
	case <-time.After(3 * time.Second):
		return nil
	}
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

// handlePermit answers a session's permission prompt (allow, always allow, reject...).
func (d *daemon) handlePermit(w http.ResponseWriter, r *http.Request) {
	body, _ := decode(r)
	a, ok := d.find(body["ID"])
	var err error
	switch {
	case !ok:
		err = errors.New("session isn't running")
	case a.Frontend != "nvim":
		err = errors.New("permissions can only be answered for sessions in nvim")
	default:
		err = runLua(a.socket, permitLua, a.ID, body["Option"])
		scanCache.expire()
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
		if err = runLua(a.socket, closeLua, a.ID); err == nil {
			// The nvim goes too, back to its shell, unless it still has work in it
			if why := runLua(a.socket, quitLua); why != nil {
				log.Printf("close %s: kept nvim open: %v", short(a.ID), why)
			}
		}
	} else {
		err = syscall.Kill(a.pid, syscall.SIGTERM)
	}
	d.mu.Lock()
	delete(d.queue, a.ID)
	delete(d.hooks, a.ID)
	d.saveQueue()
	d.mu.Unlock()
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
	}
}
