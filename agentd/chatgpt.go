package main

import (
	"bufio"
	"context"
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"
)

// ChatGPT: sessions run OpenAI's models on your ChatGPT plan, through OpenAI's "Sign in with
// ChatGPT" for open-source, self-hosted apps. One app registration ("Handy") serves every
// machine, so you approve it once; each machine signs in with its own host id and keeps its
// own tokens (refresh tokens rotate, so machines can't share them).
// The gateway sends chatgpt/<model> here (/chatgpt/v1), and this passes it to OpenAI's API
// with the current token, within the plan's rules (stored nothing, streamed, no unsupported
// fields).

const (
	chatgptAuth     = "https://auth.openai.com/api/accounts/authorize"
	chatgptToken    = "https://auth.openai.com/api/accounts/oauth/token"
	chatgptAPI      = "https://api.openai.com/v1"
	chatgptRedirect = "http://127.0.0.1:1455/auth/callback" // the phone's Handy listens here while you sign in
	chatgptScope    = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
)

var chatgptFile = filepath.Join(confDir, "chatgpt.json")

// chatgptCreds is this machine's registration and tokens.
type chatgptCreds struct {
	HostID   string    `json:"host_id"`   // this machine's ext_agent_host_id, kept forever
	ClientID string    `json:"client_id"` // issued at the first sign-in (oaiapp_…)
	Email    string    `json:"email,omitempty"`
	Subject  string    `json:"subject,omitempty"`
	IDToken  string    `json:"id_token,omitempty"`
	Access   string    `json:"access_token,omitempty"`
	Refresh  string    `json:"refresh_token,omitempty"`
	Expires  time.Time `json:"expires_at"`
	Scopes   []string  `json:"scopes,omitempty"`
}

var chatgpt struct {
	sync.Mutex // also serializes refreshes: the refresh token rotates
	creds      chatgptCreds
	loaded     bool
	pending    *chatgptLogin
	models     []ChatGPTModel
	modelsAt   time.Time
}

type chatgptLogin struct {
	state, nonce, verifier string
	client                 string // the registration it signs in with ("" for a new one)
	at                     time.Time
}

// ChatGPTModel is one model the plan can run (OpenAI's /v1/models for the account).
type ChatGPTModel struct {
	Slug string `json:"slug"`
	Name string `json:"name"`
}

// ChatGPTStatus is GET /chatgpt.
type ChatGPTStatus struct {
	SignedIn bool           `json:"signedIn"`
	Email    string         `json:"email,omitempty"`
	Models   []ChatGPTModel `json:"models"`
	// The app registration and identity, which the other machines sign in with: one
	// registration serves them all, so you approve Handy once
	ClientID string `json:"clientID,omitempty"`
	IDToken  string `json:"idToken,omitempty"`
}

// loadChatGPT reads the saved credentials (call with chatgpt locked).
func loadChatGPT() {
	if chatgpt.loaded {
		return
	}
	json.Unmarshal([]byte(readFile(chatgptFile)), &chatgpt.creds)
	if chatgpt.creds.HostID == "" {
		chatgpt.creds.HostID = "urn:uuid:" + uuid4()
		saveChatGPT()
	}
	chatgpt.loaded = true
}

func saveChatGPT() {
	b, _ := json.MarshalIndent(chatgpt.creds, "", "  ")
	tmp := chatgptFile + ".tmp"
	if os.WriteFile(tmp, b, 0o600) == nil {
		os.Rename(tmp, chatgptFile)
	}
}

func uuid4() string {
	b := make([]byte, 16)
	rand.Read(b)
	b[6], b[8] = b[6]&0x0f|0x40, b[8]&0x3f|0x80
	h := hex.EncodeToString(b)
	return h[:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:]
}

func randomString() string {
	b := make([]byte, 32)
	rand.Read(b)
	return base64.RawURLEncoding.EncodeToString(b)
}

func (d *daemon) handleChatGPT(w http.ResponseWriter, r *http.Request) {
	chatgpt.Lock()
	loadChatGPT()
	c := chatgpt.creds
	chatgpt.Unlock()
	st := ChatGPTStatus{SignedIn: c.Refresh != "", Email: c.Email, Models: []ChatGPTModel{}}
	if st.SignedIn {
		st.ClientID, st.IDToken = c.ClientID, c.IDToken
	}
	if st.SignedIn {
		if m, err := chatgptModels(); err == nil {
			st.Models = m
		}
	}
	writeJSON(w, st)
}

// handleChatGPTLogin starts a sign-in: {"url"} to open in a browser on a device that serves
// the callback on 127.0.0.1:1455 (Handy does, while it shows the sign-in). With
// {"ClientID", "IDToken", "Email"} of another machine's sign-in, it signs in with that
// registration and account, which ChatGPT doesn't ask you to approve again.
func (d *daemon) handleChatGPTLogin(w http.ResponseWriter, r *http.Request) {
	from, _ := decode(r)
	chatgpt.Lock()
	defer chatgpt.Unlock()
	loadChatGPT()
	l := &chatgptLogin{state: randomString(), nonce: randomString(), verifier: randomString(), at: time.Now(),
		client: chatgpt.creds.ClientID}
	hint, email := chatgpt.creds.IDToken, chatgpt.creds.Email
	if from["ClientID"] != "" {
		l.client, hint, email = from["ClientID"], from["IDToken"], from["Email"]
	}
	chatgpt.pending = l
	sum := sha256.Sum256([]byte(l.verifier))
	q := url.Values{
		"response_type":         {"code"},
		"ext_agent_host_id":     {chatgpt.creds.HostID},
		"redirect_uri":          {chatgptRedirect},
		"scope":                 {chatgptScope},
		"resource":              {chatgptAPI},
		"state":                 {l.state},
		"nonce":                 {l.nonce},
		"code_challenge_method": {"S256"},
		"code_challenge":        {base64.RawURLEncoding.EncodeToString(sum[:])},
	}
	if l.client == "" {
		q.Set("client_id", "dynamic_agent_client")
		q.Set("agent_name_hint", "Handy")
	} else {
		q.Set("client_id", l.client)
		if hint != "" {
			q.Set("id_token_hint", hint) // skips choosing the account
		} else if email != "" {
			q.Set("login_hint", email)
		}
	}
	writeJSON(w, map[string]string{"url": chatgptAuth + "?" + q.Encode()})
}

// handleChatGPTCallback finishes a sign-in with the URL the browser was sent back to {"URL"}.
func (d *daemon) handleChatGPTCallback(w http.ResponseWriter, r *http.Request) {
	body, ok := decode(r)
	cb, err := url.Parse(strings.TrimSpace(body["URL"]))
	if !ok || err != nil {
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}
	if err := finishChatGPTLogin(cb.Query()); err != nil {
		log.Printf("chatgpt: sign-in: %v", err)
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	go refreshCatalogSoon()
	d.handleChatGPT(w, r)
}

func finishChatGPTLogin(q url.Values) error {
	chatgpt.Lock()
	defer chatgpt.Unlock()
	loadChatGPT()
	l := chatgpt.pending
	if l == nil || time.Since(l.at) > 15*time.Minute {
		return errors.New("that sign-in expired; start again")
	}
	if e := q.Get("error"); e != "" {
		chatgpt.pending = nil
		return fmt.Errorf("ChatGPT said %s: %s", e, q.Get("error_description"))
	}
	if q.Get("state") != l.state {
		return errors.New("that link belongs to another sign-in; start again")
	}
	client := l.client
	if got := q.Get("client_id"); got != "" {
		if client != "" && got != client {
			return errors.New("ChatGPT answered for another app registration")
		}
		client = got
	}
	if client == "" {
		return errors.New("ChatGPT didn't finish registering Handy; start again")
	}
	tok, err := chatgptTokenRequest(url.Values{
		"grant_type": {"authorization_code"}, "client_id": {client}, "code": {q.Get("code")},
		"code_verifier": {l.verifier}, "redirect_uri": {chatgptRedirect}, "resource": {chatgptAPI},
	})
	chatgpt.pending = nil
	if err != nil {
		return err
	}
	// The ID token came straight from the token endpoint over TLS, which vouches for its issuer
	// (OpenID Connect Core 3.1.3.7); its claims still have to be for this sign-in
	claims, err := jwtClaims(tok.IDToken)
	if err != nil {
		return err
	}
	if claims.Nonce != l.nonce || claims.Issuer != "https://auth.openai.com" || !claims.hasAudience(client) {
		return errors.New("ChatGPT's identity token doesn't match this sign-in")
	}
	if chatgpt.creds.Subject != "" && chatgpt.creds.Subject != claims.Subject && chatgpt.creds.Refresh != "" {
		log.Printf("chatgpt: signed in as another account (%s)", claims.Email)
	}
	c := &chatgpt.creds
	c.ClientID, c.Email, c.Subject = client, claims.Email, claims.Subject
	if err := applyTokens(c, tok); err != nil {
		return err
	}
	chatgpt.models = nil
	saveChatGPT()
	log.Printf("chatgpt: signed in as %s", c.Email)
	return nil
}

type chatgptTokens struct {
	Access  string `json:"access_token"`
	Refresh string `json:"refresh_token"`
	IDToken string `json:"id_token"`
	Expires int    `json:"expires_in"`
	Scope   string `json:"scope"`
}

func applyTokens(c *chatgptCreds, t chatgptTokens) error {
	scopes := strings.Fields(t.Scope)
	if len(scopes) > 0 && !slices.Contains(scopes, "chatgpt.tokens.use.direct") {
		return errors.New("ChatGPT didn't allow using your plan (the plan-usage permission wasn't granted)")
	}
	if t.Access == "" {
		return errors.New("ChatGPT sent no access token")
	}
	c.Access, c.Expires = t.Access, time.Now().Add(time.Duration(t.Expires)*time.Second)
	if t.Refresh != "" {
		c.Refresh = t.Refresh
	}
	if t.IDToken != "" {
		c.IDToken = t.IDToken
	}
	if len(scopes) > 0 {
		c.Scopes = scopes
	}
	return nil
}

func chatgptTokenRequest(form url.Values) (chatgptTokens, error) {
	var t chatgptTokens
	resp, err := http.PostForm(chatgptToken, form)
	if err != nil {
		return t, err
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != http.StatusOK {
		var e struct {
			Error string `json:"error"`
			Desc  string `json:"error_description"`
		}
		json.Unmarshal(b, &e)
		if e.Error == "" {
			e.Error = resp.Status
		}
		return t, fmt.Errorf("ChatGPT token: %s %s", e.Error, e.Desc)
	}
	return t, json.Unmarshal(b, &t)
}

type idClaims struct {
	Issuer   string `json:"iss"`
	Subject  string `json:"sub"`
	Email    string `json:"email"`
	Nonce    string `json:"nonce"`
	Audience any    `json:"aud"`
}

func (c idClaims) hasAudience(id string) bool {
	switch a := c.Audience.(type) {
	case string:
		return a == id
	case []any:
		return slices.Contains(a, any(id))
	}
	return false
}

func jwtClaims(token string) (idClaims, error) {
	var c idClaims
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		return c, errors.New("ChatGPT sent no identity token")
	}
	b, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return c, err
	}
	return c, json.Unmarshal(b, &c)
}

// accessToken is a valid access token, refreshed when it's within 5 minutes of expiry.
func accessToken() (string, error) {
	chatgpt.Lock()
	defer chatgpt.Unlock()
	loadChatGPT()
	c := &chatgpt.creds
	if c.Refresh == "" {
		return "", errors.New("ChatGPT isn't signed in on this machine: sign in from Handy's Settings")
	}
	if time.Until(c.Expires) > 5*time.Minute {
		return c.Access, nil
	}
	t, err := chatgptTokenRequest(url.Values{"grant_type": {"refresh_token"}, "client_id": {c.ClientID},
		"refresh_token": {c.Refresh}, "resource": {chatgptAPI}})
	if err != nil {
		if strings.Contains(err.Error(), "invalid_grant") {
			c.Access, c.Refresh = "", "" // keep the registration and host id for the next sign-in
			saveChatGPT()
			return "", errors.New("ChatGPT signed this machine out: sign in again from Handy's Settings")
		}
		return "", err
	}
	if err := applyTokens(c, t); err != nil {
		return "", err
	}
	saveChatGPT()
	return c.Access, nil
}

// chatgptRefreshLoop keeps the tokens fresh, so a session's first request doesn't wait on it
// and a 30-day refresh token never lapses while the machine is up.
func chatgptRefreshLoop() {
	for {
		chatgpt.Lock()
		loadChatGPT()
		due := chatgpt.creds.Refresh != "" && time.Until(chatgpt.creds.Expires) < 10*time.Minute
		chatgpt.Unlock()
		if due {
			if _, err := accessToken(); err != nil {
				log.Printf("chatgpt: refresh: %v", err)
			}
		}
		time.Sleep(time.Minute)
	}
}

// chatgptModels lists the models the plan offers, cached for an hour.
func chatgptModels() ([]ChatGPTModel, error) {
	chatgpt.Lock()
	if chatgpt.models != nil && time.Since(chatgpt.modelsAt) < time.Hour {
		m := chatgpt.models
		chatgpt.Unlock()
		return m, nil
	}
	chatgpt.Unlock()
	tok, err := accessToken()
	if err != nil {
		return nil, err
	}
	req, _ := http.NewRequest("GET", chatgptAPI+"/models", nil)
	req.Header.Set("Authorization", "Bearer "+tok)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("ChatGPT models: %s %s", resp.Status, b[:min(len(b), 200)])
	}
	var list struct {
		Models []struct {
			Slug       string `json:"slug"`
			Name       string `json:"display_name"`
			Visibility string `json:"visibility"`
		} `json:"models"`
		Data []struct {
			ID string `json:"id"`
		} `json:"data"`
	}
	json.Unmarshal(b, &list)
	out := []ChatGPTModel{}
	for _, m := range list.Models {
		if m.Visibility == "list" || m.Visibility == "" {
			out = append(out, ChatGPTModel{m.Slug, m.Name})
		}
	}
	for _, m := range list.Data { // the usual /v1/models shape, should it answer with that
		out = append(out, ChatGPTModel{m.ID, m.ID})
	}
	chatgpt.Lock()
	chatgpt.models, chatgpt.modelsAt = out, time.Now()
	chatgpt.Unlock()
	return out, nil
}

// The Responses fields the plan's API refuses.
var chatgptUnsupported = []string{"background", "conversation", "max_output_tokens", "max_tool_calls", "metadata",
	"moderation", "multi_agent", "prompt", "prompt_cache_retention", "safety_identifier", "temperature",
	"top_logprobs", "top_p", "truncation", "user", "previous_response_id", "service_tier"}

// handleChatGPTProxy passes the gateway's OpenAI requests (/chatgpt/v1/...) to OpenAI's API
// with this machine's token. A Responses request goes out stored nothing and streamed, as the
// plan requires; when the caller didn't ask for a stream, its answer is the completed response.
func (d *daemon) handleChatGPTProxy(w http.ResponseWriter, r *http.Request) {
	fail := func(status int, msg string) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		json.NewEncoder(w).Encode(map[string]any{"error": map[string]string{"message": msg, "type": "chatgpt"}})
	}
	tok, err := accessToken()
	if err != nil {
		fail(http.StatusUnauthorized, err.Error())
		return
	}
	path := strings.TrimPrefix(r.URL.Path, "/chatgpt/v1")
	body, _ := io.ReadAll(r.Body)
	wantStream := true
	if r.Method == "POST" && strings.HasSuffix(path, "/responses") {
		var req map[string]any
		if err := json.Unmarshal(body, &req); err != nil {
			fail(http.StatusBadRequest, "not JSON")
			return
		}
		wantStream, _ = req["stream"].(bool)
		for _, k := range chatgptUnsupported {
			delete(req, k)
		}
		req["store"], req["stream"] = false, true
		// System items are refused: the same words as developer messages
		if items, ok := req["input"].([]any); ok {
			for _, it := range items {
				if m, ok := it.(map[string]any); ok && m["role"] == "system" {
					m["role"] = "developer"
				}
			}
		}
		body, _ = json.Marshal(req)
	}
	up, _ := http.NewRequestWithContext(r.Context(), r.Method, chatgptAPI+path, bytes.NewReader(body))
	up.Header.Set("Authorization", "Bearer "+tok)
	up.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(up)
	if err != nil {
		fail(http.StatusBadGateway, err.Error())
		return
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK || wantStream {
		for _, k := range []string{"Content-Type", "Retry-After"} {
			if v := resp.Header.Get(k); v != "" {
				w.Header().Set(k, v)
			}
		}
		w.WriteHeader(resp.StatusCode)
		f, _ := w.(http.Flusher)
		buf := make([]byte, 32<<10)
		limited := false
		for {
			n, err := resp.Body.Read(buf)
			if n > 0 {
				limited = limited || bytes.Contains(buf[:n], []byte(chatgptLimitCode))
				w.Write(buf[:n])
				if f != nil {
					f.Flush()
				}
			}
			if err != nil {
				if strings.HasSuffix(path, "/responses") {
					noteChatGPTLimit(limited, resp.StatusCode == http.StatusOK)
				}
				return
			}
		}
	}
	// Not streamed for the caller: the response that the stream completes with
	sc := bufio.NewScanner(resp.Body)
	sc.Buffer(make([]byte, 1<<20), 64<<20)
	for sc.Scan() {
		data, ok := strings.CutPrefix(sc.Text(), "data: ")
		if !ok {
			continue
		}
		var ev struct {
			Type     string          `json:"type"`
			Response json.RawMessage `json:"response"`
		}
		if json.Unmarshal([]byte(data), &ev) != nil {
			continue
		}
		switch ev.Type {
		case "response.completed", "response.incomplete":
			noteChatGPTLimit(false, true)
			w.Header().Set("Content-Type", "application/json")
			w.Write(ev.Response)
			return
		case "response.failed", "error":
			noteChatGPTLimit(strings.Contains(data, chatgptLimitCode), false)
			fail(http.StatusBadGateway, "ChatGPT: "+data)
			return
		}
	}
	fail(http.StatusBadGateway, "ChatGPT's stream ended without a response")
}

// handleChatGPTLogout signs this machine out: revokes the refresh token, then forgets the
// tokens (the registration and host id stay, for the next sign-in).
func (d *daemon) handleChatGPTLogout(w http.ResponseWriter, r *http.Request) {
	chatgpt.Lock()
	loadChatGPT()
	c := &chatgpt.creds
	if c.Refresh != "" {
		resp, err := http.PostForm("https://auth.openai.com/api/accounts/oauth/revoke", url.Values{
			"token": {c.Refresh}, "token_type_hint": {"refresh_token"}, "client_id": {c.ClientID}})
		if err == nil {
			resp.Body.Close()
		}
	}
	c.Access, c.Refresh, c.IDToken, c.Expires = "", "", "", time.Time{}
	chatgpt.models = nil
	saveChatGPT()
	chatgpt.Unlock()
	go refreshCatalogSoon()
	d.handleChatGPT(w, r)
}

// This refusal can be for the plan or the app. It reports neither remaining quota nor reset
// time, and no endpoint this sign-in can call does, so whether you're limited is all we know.
const chatgptLimitCode = "subscription_sharing_usage_limit_exceeded"

var chatgptLimit struct {
	sync.Mutex
	since  time.Time // when a request was first refused for the limit; zero when not limited
	loaded bool
}

// Kept over restarts, so "limit reached 2 days ago" doesn't become "just now"
var chatgptLimitFile = filepath.Join(home, ".local/state/agentd/chatgpt-limit")

// chatgptLimitLoop asks ChatGPT whether the plan has room, at start and every half hour, so
// a limit reached from Codex or ChatGPT itself, or its reset, shows without a session's
// request. The ask stops at the first word of the answer, so it costs next to nothing.
func chatgptLimitLoop() {
	time.Sleep(10 * time.Second)
	for {
		chatgpt.Lock()
		loadChatGPT()
		signedIn := chatgpt.creds.Refresh != ""
		chatgpt.Unlock()
		if signedIn {
			if err := probeChatGPT(); err != nil {
				log.Printf("chatgpt: limit check: %v", err)
			}
		}
		time.Sleep(30 * time.Minute)
	}
}

func probeChatGPT() error {
	models, err := chatgptModels()
	if err != nil {
		return err
	}
	if len(models) == 0 {
		return errors.New("no models")
	}
	tok, err := accessToken()
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	body, _ := json.Marshal(map[string]any{"model": models[0].Slug, "instructions": "Reply with OK.",
		"input": []any{map[string]any{"role": "user", "content": "OK?"}}, "store": false, "stream": true})
	req, _ := http.NewRequestWithContext(ctx, "POST", chatgptAPI+"/responses", bytes.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+tok)
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 4<<10))
		if bytes.Contains(b, []byte(chatgptLimitCode)) {
			noteChatGPTLimit(true, false)
			return nil
		}
		return fmt.Errorf("%s %s", resp.Status, b[:min(len(b), 200)])
	}
	sc := bufio.NewScanner(resp.Body)
	sc.Buffer(make([]byte, 1<<20), 16<<20)
	for sc.Scan() {
		data, ok := strings.CutPrefix(sc.Text(), "data: ")
		if !ok {
			continue
		}
		var ev struct {
			Type string `json:"type"`
		}
		json.Unmarshal([]byte(data), &ev)
		switch {
		case strings.Contains(data, chatgptLimitCode):
			noteChatGPTLimit(true, false)
			return nil
		case ev.Type == "error" || ev.Type == "response.failed":
			return fmt.Errorf("%s", data[:min(len(data), 300)])
		case strings.HasPrefix(ev.Type, "response.output_") || strings.HasPrefix(ev.Type, "response.reasoning") ||
			ev.Type == "response.completed":
			noteChatGPTLimit(false, true) // it's answering: there's room
			return nil
		}
	}
	return errors.New("the stream ended without an answer")
}

// loadChatGPTLimit reads the saved limit once (call with chatgptLimit held).
func loadChatGPTLimit() {
	if chatgptLimit.loaded {
		return
	}
	chatgptLimit.loaded = true
	if t, err := time.Parse(time.RFC3339, strings.TrimSpace(readFile(chatgptLimitFile))); err == nil {
		chatgptLimit.since = t
	}
}

// noteChatGPTLimit records a reply: refused for the plan's limit, or one that went through.
func noteChatGPTLimit(limited, ok bool) {
	chatgptLimit.Lock()
	defer chatgptLimit.Unlock()
	loadChatGPTLimit()
	switch {
	case limited && chatgptLimit.since.IsZero():
		chatgptLimit.since = time.Now().UTC()
		os.WriteFile(chatgptLimitFile, []byte(chatgptLimit.since.Format(time.RFC3339)), 0o600)
		log.Printf("chatgpt: the plan's limit is reached")
	case ok && !limited && !chatgptLimit.since.IsZero():
		chatgptLimit.since = time.Time{}
		os.Remove(chatgptLimitFile)
		log.Printf("chatgpt: under the limit again")
	}
}

func chatgptLimited() time.Time {
	chatgptLimit.Lock()
	defer chatgptLimit.Unlock()
	loadChatGPTLimit()
	return chatgptLimit.since
}
