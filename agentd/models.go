package main

import (
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
)

// Model is one model a new session can start with, as Claude's ACP agent offers them.
type Model struct {
	Value       string `json:"value"` // what to set: default, opus, fable, sonnet, haiku, a full id
	Name        string `json:"name"`
	Description string `json:"description"`
}

var modelsFile = filepath.Join(home, ".local/state/agentd/models.json")

// handleModels lists Claude Code's model aliases, for the app's names of "default" and co
// (GET /catalog has every model): the ones last seen (models.json), else the usual aliases.
func (d *daemon) handleModels(w http.ResponseWriter, r *http.Request) {
	var models []Model
	if b, err := os.ReadFile(modelsFile); err == nil && json.Unmarshal(b, &models) == nil && len(models) > 0 {
		writeJSON(w, models)
		return
	}
	writeJSON(w, []Model{{"default", "Default (recommended)", ""}, {"opus", "Opus", ""}, {"fable", "Fable", ""},
		{"sonnet", "Sonnet", ""}, {"haiku", "Haiku", ""}})
}
