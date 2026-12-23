package main

import (
	"log"
	"net/http"
	"slices"
)

// Switching a running session's model (POST /model). The switch applies from the next turn.

// handleSetModel switches a hosted session to another model {"ID", "Model"}: any model id of
// GET /catalog. The host reports the model it's on.
func (d *daemon) handleSetModel(w http.ResponseWriter, r *http.Request) {
	body, ok := decode(r)
	id, model := body["ID"], body["Model"]
	if !ok || id == "" || model == "" {
		http.Error(w, "need ID and Model", http.StatusBadRequest)
		return
	}
	if _, hosted := hostedView(id); !hosted {
		if _, running := d.find(id); running || readTranscript(id).mod.IsZero() {
			http.Error(w, "models can only be switched for sessions agentd runs", http.StatusNotFound)
			return
		}
		// Closed: your next reply resumes it on this model ("default": Claude Code's own)
		d.mu.Lock()
		if model == "default" {
			delete(d.resumeModel, id)
		} else {
			d.resumeModel[id] = model
		}
		d.mu.Unlock()
		log.Printf("model %s: %s when it resumes", short(id), model)
		writeJSON(w, map[string]bool{"ok": true})
		return
	}
	if err := hostDo(id, hostCmd{Model: model}); err != nil {
		log.Printf("model %s: %v", short(id), err)
		http.Error(w, err.Error(), http.StatusBadGateway)
		return
	}
	log.Printf("model %s: %s", short(id), model)
	writeJSON(w, map[string]bool{"ok": true})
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
