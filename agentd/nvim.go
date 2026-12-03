package main

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	"github.com/neovim/go-client/nvim"
)

type avanteChat struct {
	Generating bool `json:"generating"`
	Waiting    bool `json:"waiting"` // a tool permission prompt is open
}

// Each avante sidebar (one per tab) shows one chat; ACP chats carry the Claude session id.
const chatsLua = `
local ok, avante = pcall(require, "avante")
local out = vim.empty_dict()
if not ok then return vim.json.encode(out) end
for _, s in pairs(avante.sidebars) do
  local id = s.chat_history and s.chat_history.acp_session_id
  if id and id ~= "" then
    out[id] = { generating = s.is_generating == true, waiting = s.permission_handler ~= nil }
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
