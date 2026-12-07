package main

import (
	"crypto/sha256"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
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

func TestDownloadWithRetryRecoversFromTruncatedBodyAndTransientStatuses(t *testing.T) {
	payload := []byte("complete-archive-payload-1234567890")
	sum := sha256.Sum256(payload)
	wantSHA := hex.EncodeToString(sum[:])

	var attempts atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		n := attempts.Add(1)
		switch n {
		case 1:
			w.WriteHeader(http.StatusTooManyRequests)
		case 2:
			w.WriteHeader(http.StatusServiceUnavailable)
		case 3:
			// Advertise full Content-Length then drop connection early to simulate truncated transfer.
			w.Header().Set("Content-Length", strconv.Itoa(len(payload)+50))
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(payload[:10])
		default:
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(payload)
		}
	}))
	defer srv.Close()

	dest := filepath.Join(t.TempDir(), "asset.bin")
	var sleeps []time.Duration
	err := downloadWithRetry(
		srv.Client(),
		srv.URL+"/asset.bin",
		dest,
		wantSHA,
		5,
		20*time.Second,
		func(d time.Duration) { sleeps = append(sleeps, d) },
	)
	if err != nil {
		t.Fatalf("expected recovery after 429, 503, and truncated body, got: %v", err)
	}
	if attempts.Load() != 4 {
		t.Fatalf("expected 4 attempts, got %d", attempts.Load())
	}
	wantSleeps := []time.Duration{20 * time.Second, 30 * time.Second, 30 * time.Second}
	if !reflect.DeepEqual(sleeps, wantSleeps) {
		t.Fatalf("expected maxDelay=30s clamping, got %v, want %v", sleeps, wantSleeps)
	}
	if _, err := os.Stat(dest + ".part"); !os.IsNotExist(err) {
		t.Fatal("expected no leftover .part temp file")
	}
}

func TestDownloadWithRetryFailsFastOn403_404AndChecksumMismatch(t *testing.T) {
	var hits atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		switch r.URL.Path {
		case "/missing":
			w.WriteHeader(http.StatusNotFound)
		case "/forbidden":
			w.WriteHeader(http.StatusForbidden)
		case "/always-618":
			w.WriteHeader(618)
		default:
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("wrong-content"))
		}
	}))
	defer srv.Close()

	tmpDir := t.TempDir()
	var sleeps []time.Duration
	sleepFn := func(d time.Duration) { sleeps = append(sleeps, d) }

	// 404 and 403 must fail fast without retrying.
	for _, path := range []string{"/missing", "/forbidden"} {
		hits.Store(0)
		sleeps = nil
		dest := filepath.Join(tmpDir, strings.TrimPrefix(path, "/")+".zip")
		if err := downloadWithRetry(srv.Client(), srv.URL+path, dest, "", 5, time.Second, sleepFn); err == nil {
			t.Fatalf("expected %s to fail", path)
		}
		if hits.Load() != 1 || len(sleeps) != 0 {
			t.Fatalf("expected fail-fast on %s, got hits=%d sleeps=%v", path, hits.Load(), sleeps)
		}
	}

	// Checksum mismatch must not retry and must clean up temp/dest files.
	hits.Store(0)
	sleeps = nil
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

	// Persistent HTTP 618 exhausts retries and clamps initialDelay > maxDelay (30s).
	hits.Store(0)
	sleeps = nil
	dest618 := filepath.Join(tmpDir, "exhausted.zip")
	err = downloadWithRetry(srv.Client(), srv.URL+"/always-618", dest618, "", 3, 60*time.Second, sleepFn)
	if err == nil || !strings.Contains(err.Error(), "HTTP 618") {
		t.Fatalf("expected exhausted HTTP 618 error, got: %v", err)
	}
	if hits.Load() != 3 {
		t.Fatalf("expected 3 attempts on persistent 618, got %d", hits.Load())
	}
	if !reflect.DeepEqual(sleeps, []time.Duration{30 * time.Second, 30 * time.Second}) {
		t.Fatalf("expected initialDelay clamped to 30s, got %v", sleeps)
	}
}

func TestCompareFailsOnDroppedOrWeakenedGatedMetric(t *testing.T) {
	base := Report{
		Metrics: map[string]*Metric{
			"layout_ms": {Median: 10.0, MAD: 0.2, Lower: true, Gate: true},
			"info_kb":   {Median: 100.0, MAD: 1.0, Lower: true, Gate: false},
		},
	}

	// Dropping or renaming a gated metric must fail closed.
	curMissing := Report{
		Metrics: map[string]*Metric{
			"info_kb": {Median: 100.0, MAD: 1.0, Lower: true, Gate: false},
		},
	}
	table, regressed := compare(base, curMissing)
	if !regressed || !strings.Contains(table, "missing gated metric") {
		t.Fatalf("expected missing gated metric to fail compare, regressed=%v table=%s", regressed, table)
	}

	// Flipping cur.Gate = false while base.Gate = true must still fail on regression.
	curWeakened := Report{
		Metrics: map[string]*Metric{
			"layout_ms": {Median: 20.0, MAD: 0.2, Lower: true, Gate: false},
			"info_kb":   {Median: 100.0, MAD: 1.0, Lower: true, Gate: false},
		},
	}
	table2, regressed2 := compare(base, curWeakened)
	if !regressed2 || !strings.Contains(table2, "❌ regression") {
		t.Fatalf("expected base-gated regression to fail even when cur.Gate=false, regressed=%v table=%s", regressed2, table2)
	}

	// Null/nil baseline metric entry must not panic even when present in cur.
	baseWithNil := Report{
		Metrics: map[string]*Metric{
			"null_metric": nil,
			"info_kb":     {Median: 100.0, MAD: 1.0, Lower: true, Gate: false},
		},
	}
	curWithVal := Report{
		Metrics: map[string]*Metric{
			"null_metric": {Median: 5.0, MAD: 0.1, Lower: true, Gate: true},
			"info_kb":     {Median: 100.0, MAD: 1.0, Lower: true, Gate: false},
		},
	}
	_, regressed3 := compare(baseWithNil, curWithVal)
	if regressed3 {
		t.Fatalf("expected nil baseline metric to be skipped without panic or regression")
	}
}

