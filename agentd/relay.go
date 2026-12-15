package main

import (
	"bytes"
	"context"
	"net/http/httptest"

	"crypto/ecdsa"
	"crypto/sha256"
	"crypto/x509"
	_ "embed"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"github.com/aws/aws-lambda-go/events"
	"github.com/aws/aws-lambda-go/lambda"
	"log"
	"math/big"
	"net/http"
	"os"
	"regexp"
	"strings"
	"time"
)

// The push relay (`agentd relay`): holds the App Store app's APNs key, so agentd on anyone's
// machine can notify the official app without a key of its own. It forwards a push only for
// the real app: with the app transaction (JWS) Apple signed for that install, checked against
// Apple's root certificate. It keeps nothing and logs no content.
//
// Env: APNS_KEY (the .p8's PEM), APNS_KEY_ID, APNS_TEAM_ID. Listens on -addr (default :8080),
// or, on AWS Lambda (the binary as `bootstrap`, behind a function URL), serves its events.

//go:embed apple-root-g3.pem
var appleRootPEM []byte

var hexToken = regexp.MustCompile(`^[0-9a-f]{64,400}$`)

const relayBundle = "dev.yashanand.handy"

func runRelay(args []string) error {
	fs := flag.NewFlagSet("relay", flag.ExitOnError)
	addr := fs.String("addr", ":8080", "listen address")
	fs.Parse(args)
	key, err := parseP8([]byte(os.Getenv("APNS_KEY")))
	if err != nil {
		return fmt.Errorf("APNS_KEY: %w", err)
	}
	apns := &apnsClient{keyID: os.Getenv("APNS_KEY_ID"), teamID: os.Getenv("APNS_TEAM_ID"),
		topic: relayBundle, host: "api.push.apple.com", key: key}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(appleRootPEM) {
		return errors.New("bad Apple root certificate")
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /push", func(w http.ResponseWriter, r *http.Request) { w.Write([]byte("Handy push relay\n")) })
	mux.HandleFunc("POST /push", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Device  string          `json:"device"`
			Kind    string          `json:"kind"`
			Urgent  bool            `json:"urgent"`
			Topic   string          `json:"topic"`
			Payload json.RawMessage `json:"payload"`
			Proof   string          `json:"proof"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&req); err != nil {
			http.Error(w, "bad request", http.StatusBadRequest)
			return
		}
		if req.Topic != relayBundle || (req.Kind != "alert" && req.Kind != "liveactivity") || !hexToken.MatchString(req.Device) {
			http.Error(w, "not a Handy push", http.StatusBadRequest)
			return
		}
		if err := checkProof(req.Proof, roots, time.Now()); err != nil {
			http.Error(w, "not the Handy app: "+err.Error(), http.StatusForbidden)
			return
		}
		switch err := apns.sendAs(req.Kind, req.Device, req.Payload, req.Urgent); {
		case err == nil:
			w.WriteHeader(http.StatusOK)
		case errors.Is(err, errBadToken):
			http.Error(w, "device token rejected", http.StatusGone)
		default:
			log.Printf("apns: %v", err) // Apple's status, never the payload
			http.Error(w, "apns failed", http.StatusBadGateway)
		}
	})
	if os.Getenv("AWS_LAMBDA_RUNTIME_API") != "" {
		lambda.Start(func(ctx context.Context, e events.LambdaFunctionURLRequest) (events.LambdaFunctionURLResponse, error) {
			return serveLambda(ctx, mux, e), nil
		})
		return nil
	}
	log.Printf("push relay on %s", *addr)
	return http.ListenAndServe(*addr, mux)
}

func parseP8(b []byte) (*ecdsa.PrivateKey, error) {
	der := b
	if blk := pemBlock(b); blk != nil {
		der = blk
	}
	k, err := x509.ParsePKCS8PrivateKey(der)
	if err != nil {
		return nil, err
	}
	key, ok := k.(*ecdsa.PrivateKey)
	if !ok {
		return nil, errors.New("not an EC key")
	}
	return key, nil
}

func pemBlock(b []byte) []byte {
	s := string(b)
	i, j := strings.Index(s, "-----\n"), strings.LastIndex(s, "\n-----END")
	if i < 0 || j < i {
		return nil
	}
	out, err := base64.StdEncoding.DecodeString(strings.Join(strings.Fields(s[i+6:j]), ""))
	if err != nil {
		return nil
	}
	return out
}

// checkProof verifies a StoreKit app transaction: its x5c chain up to Apple's root, its ES256
// signature, and that it's Handy's (from the App Store or TestFlight).
func checkProof(jws string, roots *x509.CertPool, now time.Time) error {
	parts := strings.Split(jws, ".")
	if len(parts) != 3 {
		return errors.New("not a JWS")
	}
	dec := base64.RawURLEncoding.DecodeString
	hb, err := dec(parts[0])
	if err != nil {
		return err
	}
	var header struct {
		Alg string   `json:"alg"`
		X5c []string `json:"x5c"`
	}
	if json.Unmarshal(hb, &header) != nil || header.Alg != "ES256" || len(header.X5c) < 2 {
		return errors.New("bad header")
	}
	var certs []*x509.Certificate
	for _, c := range header.X5c {
		der, err := base64.StdEncoding.DecodeString(c)
		if err != nil {
			return err
		}
		cert, err := x509.ParseCertificate(der)
		if err != nil {
			return err
		}
		certs = append(certs, cert)
	}
	inter := x509.NewCertPool()
	for _, c := range certs[1:] {
		inter.AddCert(c)
	}
	// Apple's receipt certificates carry no extended key usage that Go knows: accept any
	if _, err := certs[0].Verify(x509.VerifyOptions{Roots: roots, Intermediates: inter,
		CurrentTime: now, KeyUsages: []x509.ExtKeyUsage{x509.ExtKeyUsageAny}}); err != nil {
		return fmt.Errorf("chain: %w", err)
	}
	pub, ok := certs[0].PublicKey.(*ecdsa.PublicKey)
	sig, err := dec(parts[2])
	if !ok || err != nil || len(sig) != 64 {
		return errors.New("bad signature")
	}
	sum := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if !ecdsa.Verify(pub, sum[:], new(big.Int).SetBytes(sig[:32]), new(big.Int).SetBytes(sig[32:])) {
		return errors.New("signature doesn't match")
	}
	pb, err := dec(parts[1])
	if err != nil {
		return err
	}
	var t struct {
		BundleID    string `json:"bundleId"`
		ReceiptType string `json:"receiptType"`
	}
	if err := json.Unmarshal(pb, &t); err != nil {
		return err
	}
	if t.BundleID != relayBundle || (t.ReceiptType != "Production" && t.ReceiptType != "Sandbox") {
		return errors.New("not Handy from the App Store or TestFlight")
	}
	return nil
}

// serveLambda runs a function URL request through the relay's handler.
func serveLambda(ctx context.Context, h http.Handler, e events.LambdaFunctionURLRequest) events.LambdaFunctionURLResponse {
	body := []byte(e.Body)
	if e.IsBase64Encoded {
		body, _ = base64.StdEncoding.DecodeString(e.Body)
	}
	req, err := http.NewRequestWithContext(ctx, e.RequestContext.HTTP.Method, e.RawPath, bytes.NewReader(body))
	if err != nil {
		return events.LambdaFunctionURLResponse{StatusCode: http.StatusBadRequest}
	}
	for k, v := range e.Headers {
		req.Header.Set(k, v)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return events.LambdaFunctionURLResponse{StatusCode: rec.Code, Body: rec.Body.String(),
		Headers: map[string]string{"Content-Type": rec.Header().Get("Content-Type")}}
}
