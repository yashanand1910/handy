package main

import (
	"context"
	"encoding/json"
	"errors"
	"log"
	"strings"
	"time"

	"github.com/neovim/go-client/nvim"
)

type avanteChat struct {
	Generating bool     `json:"generating"`
	Waiting    bool     `json:"waiting"` // a tool permission prompt is open
	Options    []Choice `json:"options"` // its buttons, e.g. Allow / Always allow / Reject
}

// Choice is one answer to a permission prompt.
type Choice struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}

// Each avante sidebar (one per tab) shows one chat; ACP chats carry the Claude session id.
const chatsLua = `
local ok, avante = pcall(require, "avante")
local out = vim.empty_dict()
if not ok then return vim.json.encode(out) end
for _, s in pairs(avante.sidebars) do
  local id = s.chat_history and s.chat_history.acp_session_id
  if id and id ~= "" then
    local options = {}
    if s.permission_handler then
      for _, o in ipairs(s.permission_button_options or {}) do options[#options + 1] = { id = o.id, name = o.name } end
    end
    out[id] = { generating = s.is_generating == true, waiting = s.permission_handler ~= nil, options = options }
  end
end
return vim.json.encode(out)
`

// Focus the chat's tab and code window first: avante.api.ask closes a sidebar whose code
// buffer isn't the current one.
const sendLua = `
local id, text = ...
for tab, s in pairs(require("avante").sidebars) do
  if s.chat_history and s.chat_history.acp_session_id == id then
    if vim.api.nvim_tabpage_is_valid(tab) then vim.api.nvim_set_current_tabpage(tab) end
    if s.code and s.code.winid and vim.api.nvim_win_is_valid(s.code.winid) then
      vim.api.nvim_set_current_win(s.code.winid)
    end
    return require("avante.api").ask({ question = text, without_selection = true }) and "" or "avante refused the prompt"
  end
end
return "this chat is no longer open in nvim"
`

// A new chat goes in the current tab unless that tab's chat is mid-turn, then in a new tab.
const newLua = `
local text = ...
local s = require("avante").get(false)
if s and s.is_generating then vim.cmd("tabnew") end
return require("avante.api").ask({ question = text, new_chat = true, without_selection = true }) and "" or "avante refused the prompt"
`

const readyLua = `return package.loaded["avante"] ~= nil and vim.v.vim_did_enter == 1`

func withNvim(socket string, f func(*nvim.Nvim) error) error {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	v, err := nvim.Dial(socket, nvim.DialContext(ctx))
	if err != nil {
		return err
	}
	defer v.Close()
	done := make(chan error, 1)
	go func() { done <- f(v) }()
	select {
	case err := <-done:
		return err
	case <-ctx.Done():
		return errors.New("nvim didn't answer in time")
	}
}

func avanteChats(socket string) map[string]avanteChat {
	var raw string
	chats := map[string]avanteChat{}
	if withNvim(socket, func(v *nvim.Nvim) error { return v.ExecLua(chatsLua, &raw) }) == nil {
		json.Unmarshal([]byte(raw), &chats)
	}
	return chats
}

func avanteReady(socket string) bool {
	var ok bool
	return withNvim(socket, func(v *nvim.Nvim) error { return v.ExecLua(readyLua, &ok) }) == nil && ok
}

func avanteSend(socket, id, text string) error {
	return runLua(socket, sendLua, id, text)
}

// avante can only cancel every in-flight request in this nvim, not one chat's.
const stopLua = `require("avante.api").stop() return ""`

func avanteStop(socket string) error { return runLua(socket, stopLua) }

// Closing a chat stops its Claude process and closes the sidebar showing it.
const closeLua = `
local id = ...
for _, s in pairs(require("avante").sidebars) do
  if s.chat_history and s.chat_history.acp_session_id == id then
    s:stop_acp_client()
    pcall(function() s:close() end)
    return ""
  end
end
return "this chat is no longer open in nvim"
`

// Closes the chats whose Claude is gone for good (its process died, e.g. "session/prompt
// timed out", and avante gave up reconnecting), and returns their ids. A sidebar you opened
// yourself has no client until you send, so it's left alone.
const reapLua = `
local ok, avante = pcall(require, "avante")
if not ok then return "" end
local closed = {}
for _, s in pairs(avante.sidebars) do
  local id, c = s.chat_history and s.chat_history.acp_session_id, s.acp_client
  if id and id ~= "" and c and c.connection_state == "disconnected" and not c.reconnect_pending then
    s:stop_acp_client()
    pcall(function() s:close() end)
    closed[#closed + 1] = id
  end
end
return table.concat(closed, " ")
`

// reapLoop cleans up after chats that ended on their own: the app no longer lists them (no
// Claude process), so it can't close them, and their nvim would sit there showing the error.
// Like closing one from the app, the nvim goes too unless it still has work in it.
func reapLoop() {
	for range time.Tick(30 * time.Second) {
		for pid, p := range readProcs() {
			socket := ""
			if p.comm == "nvim" {
				socket = nvimSocket(pid)
			}
			if socket == "" {
				continue
			}
			var ids string
			if withNvim(socket, func(v *nvim.Nvim) error { return v.ExecLua(reapLua, &ids) }) != nil || ids == "" {
				continue
			}
			for _, id := range strings.Fields(ids) {
				log.Printf("reap %s: its Claude is gone, closed its chat", short(id))
			}
			if why := runLua(socket, quitLua); why != nil {
				log.Printf("reap: kept nvim open: %v", why)
			}
			scanCache.expire()
		}
	}
}

// Quits nvim (from closing its last chat) unless another chat is still open in it or a file
// has unsaved changes. Scheduled, so the RPC call returns before nvim exits.
const quitLua = `
for _, s in pairs(require("avante").sidebars) do
  local id = s.chat_history and s.chat_history.acp_session_id
  if id and id ~= "" and s:is_open() then return "another chat is open in it" end
end
for _, b in ipairs(vim.api.nvim_list_bufs()) do
  if vim.bo[b].buftype == "" and vim.bo[b].modified then
    return "unsaved changes in " .. vim.fn.fnamemodify(vim.api.nvim_buf_get_name(b), ":~:.")
  end
end
vim.schedule(function() vim.cmd("qa!") end)
return ""
`

// Loads a Claude session into avante's sidebar by id (avante replays its conversation).
const resumeLua = `
local id, cwd = ...
require("avante.acp_session_selector").resume(vim.api.nvim_get_current_buf(), { sessionId = id, cwd = cwd })
return ""
`

// Empty once the session's chat is open and avante has finished loading it.
const loadedLua = `
local id = ...
for _, s in pairs(require("avante").sidebars) do
  local h = s.chat_history
  if h and h.acp_session_id == id then
    if s.pending_acp_import or h.acp_session_import_pending then return "loading" end
    return ""
  end
end
return "not open"
`

// Answers the chat's open permission prompt with one of its options.
const permitLua = `
local id, option = ...
for _, s in pairs(require("avante").sidebars) do
  if s.chat_history and s.chat_history.acp_session_id == id then
    local handler = s.permission_handler
    if not handler then return "nothing is waiting for permission" end
    for _, o in ipairs(s.permission_button_options or {}) do
      if o.id == option then
        vim.schedule(function() handler(option) end)
        return ""
      end
    end
    return "that isn't one of the choices"
  end
end
return "this chat is no longer open in nvim"
`

func avanteNew(socket, text string) error {
	return runLua(socket, newLua, text)
}

func runLua(socket, code string, args ...any) error {
	var msg string
	if err := withNvim(socket, func(v *nvim.Nvim) error { return v.ExecLua(code, &msg, args...) }); err != nil {
		return err
	}
	if msg != "" {
		return errors.New(msg)
	}
	return nil
}
