package main

import (
	"errors"
	"log"
	"net/http"
	"slices"
	"sync"
	"time"

	"github.com/neovim/go-client/nvim"
)

// Switching a running session's model (POST /model). The switch applies from the next turn;
// until a reply comes from another model, the session reports the chosen one.

var picked struct {
	sync.Mutex
	m map[string]pick // session id -> the model chosen, and the model it replaced
}

type pick struct{ model, from string }

// pickedModel is the model chosen for a session, while its replies still come from the
// model it replaced.
func pickedModel(id, latest string) (string, bool) {
	picked.Lock()
	defer picked.Unlock()
	p, ok := picked.m[id]
	if !ok {
		return "", false
	}
	if latest != p.from { // a reply came from another model: the transcript says it now
		delete(picked.m, id)
		return "", false
	}
	return p.model, true
}

// handleSetModel switches a session to another model {"ID", "Model"}: any model id of
// GET /catalog. The session has to be hosted, or open in nvim (its chat takes the switch).
func (d *daemon) handleSetModel(w http.ResponseWriter, r *http.Request) {
	body, ok := decode(r)
	id, model := body["ID"], body["Model"]
	if !ok || id == "" || model == "" {
		http.Error(w, "need ID and Model", http.StatusBadRequest)
		return
	}
	if _, hosted := hostedView(id); hosted { // the host reports the model itself
		if err := hostDo(id, hostCmd{Model: model}); err != nil {
			log.Printf("model %s: %v", short(id), err)
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		log.Printf("model %s: %s", short(id), model)
		writeJSON(w, map[string]bool{"ok": true})
		return
	}
	var socket string
	for _, a := range d.sessions() {
		if a.ID == id {
			socket = a.socket
		}
	}
	if socket == "" {
		http.Error(w, "this session isn't open in nvim on this machine", http.StatusNotFound)
		return
	}
	if err := setChatModel(socket, id, model); err != nil {
		log.Printf("model %s: %v", short(id), err)
		http.Error(w, err.Error(), http.StatusBadGateway)
		return
	}
	picked.Lock()
	if picked.m == nil {
		picked.m = map[string]pick{}
	}
	picked.m[id] = pick{model, readTranscript(id).modelID}
	picked.Unlock()
	log.Printf("model %s: %s", short(id), model)
	writeJSON(w, map[string]bool{"ok": true})
}

// setChatModel sets the model of an avante chat and waits for Claude to confirm it.
func setChatModel(socket, id, model string) error {
	if err := runLua(socket, setModelLua, id, model); err != nil {
		return err
	}
	result := ""
	for deadline := time.Now().Add(15 * time.Second); result == "" && time.Now().Before(deadline); time.Sleep(300 * time.Millisecond) {
		withNvim(socket, func(v *nvim.Nvim) error { return v.ExecLua(modelSetLua, &result) })
	}
	switch result {
	case "ok":
		return nil
	case "":
		return errors.New("Claude didn't confirm the model")
	}
	return errors.New(result)
}

var efforts = []string{"low", "medium", "high", "xhigh", "max"}

// handleSetEffort sets a hosted session's effort {"ID", "Effort"} from its next request:
// how hard Claude thinks, and (through the gateway) other labs' reasoning effort.
func (d *daemon) handleSetEffort(w http.ResponseWriter, r *http.Request) {
	body, ok := decode(r)
	id, effort := body["ID"], body["Effort"]
	if !ok || id == "" || !slices.Contains(efforts, effort) {
		http.Error(w, "need ID and Effort (low, medium, high, xhigh or max)", http.StatusBadRequest)
		return
	}
	if _, hosted := hostedView(id); !hosted {
		http.Error(w, "effort can only be set for sessions agentd runs", http.StatusNotFound)
		return
	}
	if err := hostDo(id, hostCmd{Effort: effort}); err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
		return
	}
	log.Printf("effort %s: %s", short(id), effort)
	writeJSON(w, map[string]bool{"ok": true})
}
