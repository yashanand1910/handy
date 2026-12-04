package main

import (
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"time"

	"github.com/neovim/go-client/nvim"
)

// Model is one model a new session can start with, as Claude's ACP agent offers them.
type Model struct {
	Value       string `json:"value"` // what to set: default, opus, fable, sonnet, haiku, a full id
	Name        string `json:"name"`
	Description string `json:"description"`
}

var modelsFile = filepath.Join(home, ".local/state/agentd/models.json")

// The models a running avante chat offers (its ACP agent's "model" option).
const modelsLua = `
local out = {}
for _, s in pairs(require("avante").sidebars) do
  local c = s.acp_client
  if c and c.config_options then
    for _, o in ipairs(c.config_options) do
      if o.category == "model" and o.options then
        for _, v in ipairs(o.options) do out[#out + 1] = { value = v.value, name = v.name, description = v.description or "" } end
        return vim.json.encode(out)
      end
    end
  end
end
return ""
`

// handleModels lists the models to start a session with: live from a running chat when
// there is one (and remembered), else the last ones seen, else the usual aliases.
func (d *daemon) handleModels(w http.ResponseWriter, r *http.Request) {
	for _, a := range d.sessions() {
		if a.socket == "" {
			continue
		}
		var raw string
		if withNvim(a.socket, func(v *nvim.Nvim) error { return v.ExecLua(modelsLua, &raw) }) == nil && raw != "" {
			var models []Model
			if json.Unmarshal([]byte(raw), &models) == nil && len(models) > 0 {
				os.WriteFile(modelsFile, []byte(raw), 0o600)
				writeJSON(w, models)
				return
			}
		}
	}
	var models []Model
	if b, err := os.ReadFile(modelsFile); err == nil && json.Unmarshal(b, &models) == nil && len(models) > 0 {
		writeJSON(w, models)
		return
	}
	writeJSON(w, []Model{{"default", "Default (recommended)", ""}, {"opus", "Opus", ""}, {"fable", "Fable", ""},
		{"sonnet", "Sonnet", ""}, {"haiku", "Haiku", ""}})
}

// Opens a new chat and connects Claude without a prompt, so a model can be set first.
// new_chat matters: a fresh nvim otherwise reopens the project's latest chat, and the
// prompt would go into that (possibly running) session.
// The new chat starts unconnected (opening it drops the connection made for the old one),
// so connect it explicitly.
const connectLua = `
if not require("avante.api").ask({ new_chat = true, without_selection = true }) then return "avante refused to open a chat" end
require("avante").get():handle_submit("")
return ""
`

// The chat's session id once Claude is connected and offers its options, else "".
const connectedLua = `
local s = require("avante").get()
local h = s and s.chat_history
if h and h.acp_session_id and h.acp_session_id ~= "" and s.acp_client and s.acp_client.config_options then
  return h.acp_session_id
end
return ""
`

// Sets the chat's model; the result lands in vim.g.handy_model ("ok" or the error).
const setModelLua = `
local id, model = ...
local s = require("avante").get()
vim.g.handy_model = nil
for _, o in ipairs(s.acp_client.config_options) do
  if o.category == "model" then
    s.acp_client:set_session_option(id, o.id, model, function(_, err)
      vim.schedule(function() vim.g.handy_model = err and (err.message or "failed") or "ok" end)
    end)
    return ""
  end
end
return "Claude offers no model choice"
`

const modelSetLua = `return vim.g.handy_model or ""`

// The prompt, into the chat that's open (the one whose model was just set).
const askLua = `
local text = ...
return require("avante.api").ask({ question = text, without_selection = true }) and "" or "avante refused the prompt"
`

// startWithModel connects a fresh nvim's chat to Claude, switches it to model, then sends the
// prompt. It returns the session id.
func startWithModel(socket, model, prompt string) (string, error) {
	if err := runLua(socket, connectLua); err != nil {
		return "", err
	}
	id := ""
	for deadline := time.Now().Add(40 * time.Second); time.Now().Before(deadline); time.Sleep(500 * time.Millisecond) {
		if withNvim(socket, func(v *nvim.Nvim) error { return v.ExecLua(connectedLua, &id) }) == nil && id != "" {
			break
		}
	}
	if id == "" {
		return "", errors.New("Claude didn't connect in time")
	}
	// Never prompt into a session that already exists
	if len(readTranscript(id).messages) > 0 {
		return "", errors.New("avante reopened an existing chat instead of a new one; nothing was sent")
	}
	if err := runLua(socket, setModelLua, id, model); err != nil {
		return "", err
	}
	result := ""
	for deadline := time.Now().Add(15 * time.Second); result == "" && time.Now().Before(deadline); time.Sleep(300 * time.Millisecond) {
		withNvim(socket, func(v *nvim.Nvim) error { return v.ExecLua(modelSetLua, &result) })
	}
	if result != "ok" {
		if result == "" {
			result = "Claude didn't confirm the model"
		}
		return "", errors.New(result)
	}
	return id, runLua(socket, askLua, prompt)
}
