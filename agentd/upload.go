package main

import (
	"bytes"
	"errors"
	"fmt"
	"image"
	"image/draw"
	_ "image/gif"
	"image/jpeg"
	_ "image/png"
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
	switch http.DetectContentType(data) {
	case "image/jpeg":
	case "image/png", "image/gif":
		if data, err = toJPEG(data); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
	default:
		http.Error(w, "need a JPEG, PNG or GIF", http.StatusBadRequest)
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

// toJPEG turns a PNG or GIF (what a desktop clipboard or a screenshot gives Neovim) into
// the JPEG everything else expects, transparency on white.
func toJPEG(data []byte) ([]byte, error) {
	// Checked before decoding: a tiny file can claim an enormous picture
	cfg, _, err := image.DecodeConfig(bytes.NewReader(data))
	if err != nil || cfg.Width*cfg.Height > 50_000_000 {
		return nil, errors.New("can't read the picture, or it's over 50 megapixels")
	}
	img, _, err := image.Decode(bytes.NewReader(data))
	if err != nil {
		return nil, err
	}
	flat := image.NewRGBA(img.Bounds())
	draw.Draw(flat, flat.Bounds(), image.White, image.Point{}, draw.Src)
	draw.Draw(flat, flat.Bounds(), img, img.Bounds().Min, draw.Over)
	var out bytes.Buffer
	err = jpeg.Encode(&out, flat, &jpeg.Options{Quality: 90})
	return out.Bytes(), err
}

// handleUploaded serves a photo /upload saved, for the app's thumbnails in the chat.
func handleUploaded(w http.ResponseWriter, r *http.Request) {
	name := filepath.Base(r.PathValue("name")) // no way out of the uploads
	w.Header().Set("Cache-Control", "private, max-age=31536000, immutable")
	http.ServeFile(w, r, filepath.Join(uploadsDir, name))
}
