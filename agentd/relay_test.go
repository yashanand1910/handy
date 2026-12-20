package main

import (
	"context"
	"io"
	"net/http"

	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/json"
	"github.com/aws/aws-lambda-go/events"
	"math/big"
	"strings"
	"testing"
	"time"
)

// A test CA standing in for Apple's: root, intermediate, leaf, as StoreKit's x5c has them.
func testChain(t *testing.T) (*x509.CertPool, *ecdsa.PrivateKey, []string) {
	mk := func(cn string, parent *x509.Certificate, parentKey *ecdsa.PrivateKey, ca bool) (*x509.Certificate, *ecdsa.PrivateKey, []byte) {
		key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		tmpl := &x509.Certificate{SerialNumber: big.NewInt(time.Now().UnixNano()), Subject: pkix.Name{CommonName: cn},
			NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour), IsCA: ca, BasicConstraintsValid: true,
			KeyUsage: x509.KeyUsageCertSign | x509.KeyUsageDigitalSignature}
		if parent == nil {
			parent, parentKey = tmpl, key
		}
		der, err := x509.CreateCertificate(rand.Reader, tmpl, parent, &key.PublicKey, parentKey)
		if err != nil {
			t.Fatal(err)
		}
		c, _ := x509.ParseCertificate(der)
		return c, key, der
	}
	root, rootKey, rootDER := mk("root", nil, nil, true)
	inter, interKey, interDER := mk("inter", root, rootKey, true)
	_, leafKey, leafDER := mk("leaf", inter, interKey, false)
	pool := x509.NewCertPool()
	pool.AddCert(root)
	b := base64.StdEncoding.EncodeToString
	return pool, leafKey, []string{b(leafDER), b(interDER), b(rootDER)}
}

func sign(t *testing.T, key *ecdsa.PrivateKey, x5c []string, claims map[string]any) string {
	enc := base64.RawURLEncoding.EncodeToString
	h, _ := json.Marshal(map[string]any{"alg": "ES256", "x5c": x5c})
	c, _ := json.Marshal(claims)
	unsigned := enc(h) + "." + enc(c)
	sum := sha256.Sum256([]byte(unsigned))
	r, s, err := ecdsa.Sign(rand.Reader, key, sum[:])
	if err != nil {
		t.Fatal(err)
	}
	sig := make([]byte, 64)
	r.FillBytes(sig[:32])
	s.FillBytes(sig[32:])
	return unsigned + "." + enc(sig)
}

func TestCheckProof(t *testing.T) {
	roots, key, x5c := testChain(t)
	now := time.Now()
	good := map[string]any{"bundleId": relayBundle, "receiptType": "Production", "appVersion": "1"}
	if err := checkProof(sign(t, key, x5c, good), roots, now); err != nil {
		t.Fatalf("good proof rejected: %v", err)
	}
	with := func(k string, v any) map[string]any {
		m := map[string]any{}
		for a, b := range good {
			m[a] = b
		}
		m[k] = v
		return m
	}
	bad := map[string]string{
		"xcode":     sign(t, key, x5c, with("receiptType", "Xcode")),
		"other app": sign(t, key, x5c, with("bundleId", "com.example")),
		"garbage":   "a.b.c",
	}
	// Signed by someone else's chain
	_, otherKey, otherX5c := testChain(t)
	bad["other chain"] = sign(t, otherKey, otherX5c, good)
	// Claims changed after signing
	p := strings.Split(sign(t, key, x5c, good), ".")
	c, _ := json.Marshal(with("bundleId", "x"))
	bad["tampered"] = p[0] + "." + base64.RawURLEncoding.EncodeToString(c) + "." + p[2]
	for name, jws := range bad {
		if checkProof(jws, roots, now) == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func TestServeLambda(t *testing.T) {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /push", func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		w.Header().Set("Content-Type", "text/plain")
		w.WriteHeader(http.StatusTeapot)
		w.Write(b)
	})
	var e events.LambdaFunctionURLRequest
	e.RawPath, e.Body, e.IsBase64Encoded = "/push", base64.StdEncoding.EncodeToString([]byte("hi")), true
	e.RequestContext.HTTP.Method = "POST"
	r := serveLambda(context.Background(), mux, e)
	if r.StatusCode != http.StatusTeapot || r.Body != "hi" {
		t.Fatalf("got %d %q", r.StatusCode, r.Body)
	}
}
