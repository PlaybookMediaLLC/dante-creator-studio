package main

import (
	"crypto/sha256"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"sync/atomic"
	"testing"
	"time"
)

func TestDownloadWithRetryRecoversFromGitHubHTTP618Redirect(t *testing.T) {
	payload := []byte("TranscribeCpp.xcframework.zip-fixture-bytes")
	sum := sha256.Sum256(payload)
	wantSHA := hex.EncodeToString(sum[:])

	var redirectHits atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/releases/download/v0.2.3/TranscribeCpp.xcframework.zip":
			n := redirectHits.Add(1)
			if n <= 2 {
				http.Redirect(w, r, "/release-assets/expired-jwt", http.StatusFound)
				return
			}
			http.Redirect(w, r, "/release-assets/fresh-jwt", http.StatusFound)
		case "/release-assets/expired-jwt":
			w.WriteHeader(618)
			_, _ = w.Write([]byte("jwt:expired"))
		case "/release-assets/fresh-jwt":
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(payload)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	dest := filepath.Join(t.TempDir(), "TranscribeCpp.xcframework.zip")
	var sleeps []time.Duration
	err := downloadWithRetry(
		srv.Client(),
		srv.URL+"/releases/download/v0.2.3/TranscribeCpp.xcframework.zip",
		dest,
		wantSHA,
		5,
		1*time.Second,
		func(d time.Duration) { sleeps = append(sleeps, d) },
	)
	if err != nil {
		t.Fatalf("expected downloadWithRetry to recover from HTTP 618, got: %v", err)
	}
	if got := redirectHits.Load(); got != 3 {
		t.Fatalf("expected 3 fresh redirect requests, got %d", got)
	}
	wantSleeps := []time.Duration{1 * time.Second, 2 * time.Second}
	if !reflect.DeepEqual(sleeps, wantSleeps) {
		t.Fatalf("unexpected retry sleeps: got %v, want %v", sleeps, wantSleeps)
	}
	data, err := os.ReadFile(dest)
	if err != nil {
		t.Fatalf("failed reading downloaded file: %v", err)
	}
	if !reflect.DeepEqual(data, payload) {
		t.Fatalf("downloaded bytes mismatch: got %q, want %q", data, payload)
	}
	if _, err := os.Stat(dest + ".part"); !os.IsNotExist(err) {
		t.Fatal("expected no leftover .part temp file")
	}
}

func TestDownloadWithRetryFailsFastOn404AndChecksumMismatch(t *testing.T) {
	var hits atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		if r.URL.Path == "/missing" {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("wrong-content"))
	}))
	defer srv.Close()

	tmpDir := t.TempDir()
	var sleeps []time.Duration
	sleepFn := func(d time.Duration) { sleeps = append(sleeps, d) }

	// 404 must not retry.
	dest404 := filepath.Join(tmpDir, "missing.zip")
	if err := downloadWithRetry(srv.Client(), srv.URL+"/missing", dest404, "", 5, time.Second, sleepFn); err == nil {
		t.Fatal("expected HTTP 404 to fail")
	}
	if hits.Load() != 1 || len(sleeps) != 0 {
		t.Fatalf("expected fail-fast on HTTP 404, got hits=%d sleeps=%v", hits.Load(), sleeps)
	}

	// Checksum mismatch must not retry and must clean up temp/dest files.
	hits.Store(0)
	destBad := filepath.Join(tmpDir, "bad.zip")
	err := downloadWithRetry(srv.Client(), srv.URL+"/asset", destBad, "0000000000000000000000000000000000000000000000000000000000000000", 5, time.Second, sleepFn)
	if err == nil {
		t.Fatal("expected checksum mismatch to fail")
	}
	if hits.Load() != 1 || len(sleeps) != 0 {
		t.Fatalf("expected fail-fast on checksum mismatch, got hits=%d sleeps=%v", hits.Load(), sleeps)
	}
	for _, p := range []string{destBad, destBad + ".part"} {
		if _, statErr := os.Stat(p); !os.IsNotExist(statErr) {
			t.Fatalf("expected %s to be absent after checksum mismatch", p)
		}
	}
}
