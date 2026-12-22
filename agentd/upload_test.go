package main

import (
	"bytes"
	"encoding/json"
	"image"
	"image/color"
	"image/png"
	"net/http"
	"net/http/httptest"
	"os"
	"testing"
)

// Neovim's clipboard hands over PNGs; what's kept is the JPEG the app and Claude expect.
func TestUploadPNG(t *testing.T) {
	old := uploadsDir
	uploadsDir = t.TempDir()
	defer func() { uploadsDir = old }()
	img := image.NewNRGBA(image.Rect(0, 0, 4, 4)) // fully transparent
	var body bytes.Buffer
	png.Encode(&body, img)
	w := httptest.NewRecorder()
	handleUpload(w, httptest.NewRequest("POST", "/upload", &body))
	var out map[string]string
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &out) != nil {
		t.Fatalf("%d %s", w.Code, w.Body)
	}
	data, _ := os.ReadFile(out["path"])
	got, format, err := image.Decode(bytes.NewReader(data))
	if err != nil || format != "jpeg" {
		t.Fatalf("kept %q: %v", format, err)
	}
	if c := color.GrayModel.Convert(got.At(1, 1)).(color.Gray); c.Y < 250 {
		t.Errorf("transparency should flatten onto white, got %d", c.Y)
	}
}
