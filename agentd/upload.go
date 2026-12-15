package main

import (
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"time"
)

var uploadsDir = filepath.Join(home, ".local/state/agentd/uploads")

// handleUpload saves a photo from the app (a JPEG body) and returns its path, which the app
// puts in the message so Claude can read the image.
func handleUpload(w http.ResponseWriter, r *http.Request) {
	data, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 20<<20))
	if err != nil || len(data) == 0 {
		http.Error(w, "need an image under 20 MB", http.StatusBadRequest)
		return
	}
	if http.DetectContentType(data) != "image/jpeg" {
		http.Error(w, "need a JPEG", http.StatusBadRequest)
		return
	}
	os.MkdirAll(uploadsDir, 0o700)
	path := filepath.Join(uploadsDir, fmt.Sprintf("photo-%s.jpg", time.Now().Format("20060102-150405.000")))
	if err := os.WriteFile(path, data, 0o600); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	writeJSON(w, map[string]string{"path": path})
}

// handleUploaded serves a photo /upload saved, for the app's thumbnails in the chat.
func handleUploaded(w http.ResponseWriter, r *http.Request) {
	name := filepath.Base(r.PathValue("name")) // no way out of the uploads
	w.Header().Set("Cache-Control", "private, max-age=31536000, immutable")
	http.ServeFile(w, r, filepath.Join(uploadsDir, name))
}
