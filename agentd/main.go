// agentd runs this machine's Claude sessions and serves them to the Handy app and handy.nvim
// (github.com/yashanand1910/handy), and drives the app's Live Activity over APNs.
// It listens on localhost only; cloudflared publishes it as https://handy-<name>.yashanand.dev.
package main

import (
	"crypto/subtle"
	"encoding/json"
	"flag"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

var (
	home    = os.Getenv("HOME")
	confDir = filepath.Join(home, ".config/agentd")
)

// machineName is ~/.config/agentd/name, else the hostname.
func machineName() string {
	if name := strings.TrimSpace(readFile(filepath.Join(confDir, "name"))); name != "" {
		return name
	}
	name, _ := os.Hostname()
	return name
}

func main() {
	addr := flag.String("addr", "127.0.0.1:7787", "listen address")
	flag.Parse()
	// On AWS Lambda this binary is the push relay, started with no arguments
	if os.Getenv("AWS_LAMBDA_RUNTIME_API") != "" {
		if err := runRelay(nil); err != nil {
			log.Fatal(err)
		}
		return
	}
	switch flag.Arg(0) {
	case "hook": // run by Claude Code on session events
		runHook()
		return
	case "host": // one session's claude, started by agentd (host.go)
		runHost(flag.Args()[1:])
		return
	case "op": // a spawn or terminate, started by agentd (ops.go)
		runOp(flag.Arg(1))
		return
	case "relay": // Handy's push relay (relay.go), not on your machines
		if err := runRelay(flag.Args()[1:]); err != nil {
			log.Fatal(err)
		}
		return
	case "setup": // first run on a new machine (setup.go)
		if err := runSetup(flag.Args()[1:]); err != nil {
			log.Fatal(err)
		}
		return
	case "gateway": // the model gateway (gateway.go)
		if err := runGateway(flag.Args()[1:]); err != nil {
			log.Fatal(err)
		}
		return
	case "install-hooks":
		bin, _ := os.Executable()
		if err := installHooks(bin); err != nil {
			log.Fatal(err)
		}
		return
	case "uninstall": // undoes setup (setup.go)
		if err := runUninstall(); err != nil {
			log.Fatal(err)
		}
		return
	}

	token := strings.TrimSpace(readFile(filepath.Join(confDir, "token")))
	if token == "" {
		log.Fatalf("no token in %s/token (run `agentd setup`)", confDir)
	}
	name := machineName()
	d := newDaemon(name)
	go d.pushLoop()
	go d.queueLoop()
	go d.opPushLoop()
	go fetchLoop()
	go d.catalogLoop()
	go chatgptRefreshLoop()
	go chatgptLimitLoop()
	go currentInfo() // the first read is slow (AWS)

	mux := http.NewServeMux()
	mux.HandleFunc("GET /state", d.handleState)
	mux.HandleFunc("GET /sessions/{id}/messages", d.handleMessages)
	mux.HandleFunc("GET /sessions/{id}/asks", d.handleAsks)
	mux.HandleFunc("GET /sessions/{id}/edits", d.handleEdits)
	mux.HandleFunc("POST /permit", d.handlePermit)
	mux.HandleFunc("POST /send", d.handleSend)
	mux.HandleFunc("POST /upload", handleUpload)
	mux.HandleFunc("GET /uploads/{name}", handleUploaded)
	mux.HandleFunc("POST /new", d.handleNew)
	mux.HandleFunc("POST /push", d.handlePush)
	mux.HandleFunc("POST /seen", d.handleSeen)
	mux.HandleFunc("POST /hook", d.handleHook)
	mux.HandleFunc("POST /unqueue", d.handleUnqueue)
	mux.HandleFunc("POST /retry", d.handleRetry)
	mux.HandleFunc("POST /stop", d.handleStop)
	mux.HandleFunc("POST /close", d.handleClose)
	mux.HandleFunc("GET /history", d.handleHistory)
	mux.HandleFunc("GET /releases", d.handleReleases)
	mux.HandleFunc("GET /usage", d.handleUsage)
	mux.HandleFunc("GET /models", d.handleModels)
	mux.HandleFunc("GET /catalog", d.handleCatalog)
	mux.HandleFunc("POST /model", d.handleSetModel)
	mux.HandleFunc("POST /effort", d.handleSetEffort)
	mux.HandleFunc("POST /autoresume", d.handleAutoResume)
	mux.HandleFunc("POST /catalog/dismiss", d.handleCatalogDismiss)
	mux.HandleFunc("GET /chatgpt", d.handleChatGPT)
	mux.HandleFunc("POST /chatgpt/login", d.handleChatGPTLogin)
	mux.HandleFunc("POST /chatgpt/callback", d.handleChatGPTCallback)
	mux.HandleFunc("POST /chatgpt/logout", d.handleChatGPTLogout)
	mux.HandleFunc("/chatgpt/v1/", d.handleChatGPTProxy)
	mux.HandleFunc("GET /machines", d.handleMachines)
	mux.HandleFunc("GET /events", d.handleEvents)
	mux.HandleFunc("GET /regions", d.handleRegions)
	mux.HandleFunc("GET /instance-types", d.handleInstanceTypes)
	mux.HandleFunc("GET /instances", d.handleInstances)
	mux.HandleFunc("POST /spawn", d.handleSpawn)
	mux.HandleFunc("POST /terminate", d.handleTerminate)
	mux.HandleFunc("POST /dismiss", d.handleDismiss)
	mux.HandleFunc("POST /update", d.handleUpdate)
	mux.HandleFunc("GET /github-repos", d.handleGithubRepos)
	mux.HandleFunc("POST /clone", d.handleClone)
	mux.HandleFunc("GET /info", d.handleInfo)
	mux.HandleFunc("GET /setup", d.handleSetup)
	mux.HandleFunc("GET /link", d.handleLink)
	mux.HandleFunc("POST /unlink", d.handleUnlink)
	mux.HandleFunc("POST /draft", d.handleDraft)
	mux.HandleFunc("GET /favicon", d.handleFavicon)
	mux.HandleFunc("GET /ping", d.handlePing)

	auth := func(w http.ResponseWriter, r *http.Request) {
		got := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
		if subtle.ConstantTimeCompare([]byte(got), []byte(token)) != 1 {
			noteUnauthorized(r)
			http.Error(w, "bad token", http.StatusUnauthorized)
			return
		}
		noteClient(r.UserAgent())
		limit := int64(1 << 20) // replies and hook events are small
		if strings.HasPrefix(r.URL.Path, "/chatgpt/v1/") {
			limit = 64 << 20 // a session's whole context, on its way to ChatGPT
		}
		r.Body = http.MaxBytesReader(w, r.Body, limit)
		mux.ServeHTTP(w, r)
	}
	log.Printf("agentd %q on %s", name, *addr)
	// No write timeout: /events streams for as long as the app is open
	srv := &http.Server{Addr: *addr, Handler: http.HandlerFunc(auth), ReadHeaderTimeout: 10 * time.Second, MaxHeaderBytes: 16 << 10}
	log.Fatal(srv.ListenAndServe())
}

// noteUnauthorized logs requests with a wrong token, at most once a minute (the hostname is
// public, so strangers will knock). It never locks anyone out: that would let them lock
// you out.
var unauthorized struct {
	sync.Mutex
	n      int
	logged time.Time
}

func noteUnauthorized(r *http.Request) {
	unauthorized.Lock()
	defer unauthorized.Unlock()
	unauthorized.n++
	if time.Since(unauthorized.logged) > time.Minute {
		from := r.Header.Get("CF-Connecting-IP") // set by Cloudflare; empty for local requests
		if from == "" {
			from = r.RemoteAddr
		}
		log.Printf("unauthorized: %d request(s) with a wrong token, last %s %s from %s", unauthorized.n, r.Method, r.URL.Path, from)
		unauthorized.n, unauthorized.logged = 0, time.Now()
	}
}

// noteClient logs each app build the first time it connects ("Handy/23 CFNetwork/...").
var clients sync.Map

func noteClient(ua string) {
	if _, seen := clients.LoadOrStore(ua, true); !seen {
		log.Printf("client %s", ua)
	}
}

func readFile(path string) string {
	b, _ := os.ReadFile(path)
	return string(b)
}

func writeJSON(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(v)
}

// decode reads the app's request body: a flat JSON object of strings.
func decode(r *http.Request) (map[string]string, bool) {
	var m map[string]string
	return m, json.NewDecoder(r.Body).Decode(&m) == nil
}
