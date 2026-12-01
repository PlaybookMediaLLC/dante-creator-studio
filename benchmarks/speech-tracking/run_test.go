package main

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestResolveRetriesHTTP618WithBackoffAndFullCacheReset(t *testing.T) {
	pkgDir := t.TempDir()
	cacheDir := filepath.Join(t.TempDir(), "spm cli cache")

	// Seed corrupt state across .build and --cache-path (artifacts, checkouts, repositories, manifests).
	pkgArtifacts := filepath.Join(pkgDir, ".build", "artifacts")
	pkgCheckouts := filepath.Join(pkgDir, ".build", "checkouts")
	wsState := filepath.Join(pkgDir, ".build", "workspace-state.json")
	cacheArtifacts := filepath.Join(cacheDir, "artifacts")
	cacheRepos := filepath.Join(cacheDir, "repositories")
	cacheManifests := filepath.Join(cacheDir, "manifests")
	for _, dir := range []string{pkgArtifacts, pkgCheckouts, cacheArtifacts, cacheRepos, cacheManifests} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	for _, f := range []string{
		filepath.Join(pkgArtifacts, "stale.bin"),
		filepath.Join(pkgCheckouts, "stale.swift"),
		wsState,
		filepath.Join(cacheArtifacts, "stale.zip"),
		filepath.Join(cacheRepos, "corrupt.git"),
		filepath.Join(cacheManifests, "manifest.db"),
	} {
		if err := os.WriteFile(f, []byte("corrupt"), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	origExec := execSwiftCommand
	origSleep := sleepDuration
	t.Cleanup(func() {
		execSwiftCommand = origExec
		sleepDuration = origSleep
	})

	var calls [][]string
	var sleeps []time.Duration
	resolveAttempts := 0
	execSwiftCommand = func(args []string, stdout, stderr io.Writer) error {
		calls = append(calls, append([]string{}, args...))
		if len(args) >= 2 && args[0] == "package" && args[1] == "resolve" {
			resolveAttempts++
			if resolveAttempts <= 2 {
				fmt.Fprintln(stderr, "error: failed downloading 'https://github.com/handy-computer/transcribe.cpp/releases/download/v0.2.3/TranscribeCpp.xcframework.zip' which is required by binary target 'CTranscribe': badResponseStatusCode(618)")
				return errors.New("exit status 1")
			}
			// On attempt 3, corrupt .build and cache contents must have been wiped (with cacheDir recreated).
			for _, p := range []string{pkgArtifacts, pkgCheckouts, wsState, cacheArtifacts, cacheRepos, cacheManifests} {
				if _, err := os.Stat(p); !os.IsNotExist(err) {
					t.Errorf("expected %s to be cleared before attempt 3", p)
				}
			}
			if info, err := os.Stat(cacheDir); err != nil || !info.IsDir() {
				t.Errorf("expected cacheDir %s to be recreated before attempt 3", cacheDir)
			}
			return nil
		}
		return nil
	}
	sleepDuration = func(d time.Duration) {
		sleeps = append(sleeps, d)
	}

	cfg := spmRetryConfig{
		maxAttempts:  5,
		initialDelay: 2 * time.Second,
		maxDelay:     10 * time.Second,
	}
	if err := resolveAndBuildSwiftPackage(pkgDir, cacheDir, cfg); err != nil {
		t.Fatalf("expected recovery on attempt 3, got error: %v", err)
	}

	if resolveAttempts != 3 {
		t.Fatalf("expected 3 resolve attempts, got %d", resolveAttempts)
	}
	if len(calls) != 4 {
		t.Fatalf("expected 3 resolve calls + 1 build call, got %d calls: %v", len(calls), calls)
	}
	wantBuild := []string{"build", "-c", "release", "--package-path", pkgDir, "--cache-path", cacheDir}
	if !reflect.DeepEqual(calls[3], wantBuild) {
		t.Fatalf("unexpected build args: got %v, want %v", calls[3], wantBuild)
	}
	wantSleeps := []time.Duration{2 * time.Second, 4 * time.Second}
	if !reflect.DeepEqual(sleeps, wantSleeps) {
		t.Fatalf("unexpected backoff sleeps: got %v, want %v", sleeps, wantSleeps)
	}
}

func TestBuildRetriesDeferredHTTP618AndExhaustionReportsAttempts(t *testing.T) {
	pkgDir := t.TempDir()
	cacheDir := filepath.Join(t.TempDir(), "spm-cache")
	if err := os.MkdirAll(filepath.Join(cacheDir, "manifests"), 0o755); err != nil {
		t.Fatal(err)
	}

	origExec := execSwiftCommand
	origSleep := sleepDuration
	t.Cleanup(func() {
		execSwiftCommand = origExec
		sleepDuration = origSleep
	})

	// Case 1: maxAttempts == 2 clears cache after attempt 1 and succeeds on attempt 2.
	buildAttempts := 0
	var sleeps []time.Duration
	execSwiftCommand = func(args []string, stdout, stderr io.Writer) error {
		if args[0] == "build" {
			buildAttempts++
			if buildAttempts == 1 {
				fmt.Fprintln(stderr, "error: failed downloading 'https://github.com/handy-computer/transcribe.cpp/releases/download/v0.2.3/TranscribeCpp.xcframework.zip': badResponseStatusCode(618)")
				return errors.New("exit status 1")
			}
			if _, err := os.Stat(filepath.Join(cacheDir, "manifests")); !os.IsNotExist(err) {
				t.Errorf("expected cache manifests to be cleared before attempt 2 when maxAttempts=2")
			}
		}
		return nil
	}
	sleepDuration = func(d time.Duration) {
		sleeps = append(sleeps, d)
	}

	cfg := spmRetryConfig{maxAttempts: 2, initialDelay: 3 * time.Second, maxDelay: 10 * time.Second}
	if err := resolveAndBuildSwiftPackage(pkgDir, cacheDir, cfg); err != nil {
		t.Fatalf("expected deferred download retry to succeed, got: %v", err)
	}
	if buildAttempts != 2 {
		t.Fatalf("expected 2 build attempts, got %d", buildAttempts)
	}
	if !reflect.DeepEqual(sleeps, []time.Duration{3 * time.Second}) {
		t.Fatalf("unexpected sleeps: %v", sleeps)
	}

	// Case 2: exhausted transient download retries on build return a wrapped attempt count.
	buildAttempts = 0
	sleeps = nil
	execSwiftCommand = func(args []string, stdout, stderr io.Writer) error {
		if args[0] == "build" {
			buildAttempts++
			fmt.Fprintln(stderr, "error: failed downloading binary target: badResponseStatusCode(618)")
			return errors.New("exit status 1")
		}
		return nil
	}
	err := resolveAndBuildSwiftPackage(pkgDir, "", spmRetryConfig{maxAttempts: 3, initialDelay: 2 * time.Second, maxDelay: 3 * time.Second})
	if err == nil || !strings.Contains(err.Error(), "swift build failed after 3 attempts") {
		t.Fatalf("expected wrapped build exhaustion error, got: %v", err)
	}
	if buildAttempts != 3 {
		t.Fatalf("expected 3 build attempts, got %d", buildAttempts)
	}
	if !reflect.DeepEqual(sleeps, []time.Duration{2 * time.Second, 3 * time.Second}) {
		t.Fatalf("unexpected clamped build sleeps: %v", sleeps)
	}
}

func TestBuildFailsFastOnSwiftCompilerError(t *testing.T) {
	pkgDir := t.TempDir()
	origExec := execSwiftCommand
	origSleep := sleepDuration
	t.Cleanup(func() {
		execSwiftCommand = origExec
		sleepDuration = origSleep
	})

	buildAttempts := 0
	var sleeps []time.Duration
	execSwiftCommand = func(args []string, stdout, stderr io.Writer) error {
		if args[0] == "build" {
			buildAttempts++
			fmt.Fprintln(stderr, "Sources/bench/main.swift:42:10: error: cannot find 'undefinedSymbol' in scope")
			return errors.New("exit status 1")
		}
		return nil
	}
	sleepDuration = func(d time.Duration) {
		sleeps = append(sleeps, d)
	}

	cfg := spmRetryConfig{maxAttempts: 5, initialDelay: 5 * time.Second, maxDelay: 60 * time.Second}
	err := resolveAndBuildSwiftPackage(pkgDir, "", cfg)
	if err == nil || !strings.Contains(err.Error(), "swift build failed:") {
		t.Fatalf("expected wrapped compiler failure error, got: %v", err)
	}
	if buildAttempts != 1 {
		t.Fatalf("expected fail-fast (1 build attempt) on compiler error, got %d", buildAttempts)
	}
	if len(sleeps) != 0 {
		t.Fatalf("expected no retry sleeps on compiler error, got %v", sleeps)
	}
}

func TestResolveExhaustsRetriesWithClampedBackoff(t *testing.T) {
	pkgDir := t.TempDir()
	origExec := execSwiftCommand
	origSleep := sleepDuration
	t.Cleanup(func() {
		execSwiftCommand = origExec
		sleepDuration = origSleep
	})

	attempts := 0
	var sleeps []time.Duration
	execSwiftCommand = func(args []string, stdout, stderr io.Writer) error {
		attempts++
		return errors.New("exit status 1")
	}
	sleepDuration = func(d time.Duration) {
		sleeps = append(sleeps, d)
	}

	cfg := spmRetryConfig{maxAttempts: 4, initialDelay: 8 * time.Second, maxDelay: 12 * time.Second}
	err := resolveAndBuildSwiftPackage(pkgDir, "", cfg)
	if err == nil || !strings.Contains(err.Error(), "after 4 attempts") {
		t.Fatalf("expected exhausted retry error, got: %v", err)
	}
	if attempts != 4 {
		t.Fatalf("expected 4 attempts, got %d", attempts)
	}
	wantSleeps := []time.Duration{8 * time.Second, 12 * time.Second, 12 * time.Second}
	if !reflect.DeepEqual(sleeps, wantSleeps) {
		t.Fatalf("unexpected clamped sleeps: got %v, want %v", sleeps, wantSleeps)
	}
}

func TestLoadSPMCachePathAndRetryConfigValidation(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home+"//")

	unsafe := []string{
		"/", "/tmp", "/var", "/private/tmp", "/private/var", "/Users", "/home",
		home, "//tmp", "/foo", ".", "..", "../sibling", "/tmp/../tmp", "/./tmp", "-bad",
	}
	for _, p := range unsafe {
		t.Setenv("SPM_CACHE_PATH", p)
		if _, err := loadSPMCachePath(); err == nil {
			t.Errorf("expected unsafe SPM_CACHE_PATH %q to be rejected", p)
		}
	}

	valid := filepath.Join(home, "spm-cli-cache")
	t.Setenv("SPM_CACHE_PATH", valid+"/")
	got, err := loadSPMCachePath()
	if err != nil || got != valid {
		t.Fatalf("expected valid cache path %q, got (%q, %v)", valid, got, err)
	}

	for _, bad := range []string{"0", "-1", "abc", "+5"} {
		t.Setenv("SPM_RESOLVE_MAX_ATTEMPTS", bad)
		if _, err := loadSPMRetryConfig(); err == nil {
			t.Errorf("expected invalid SPM_RESOLVE_MAX_ATTEMPTS=%q to be rejected", bad)
		}
	}
	t.Setenv("SPM_RESOLVE_MAX_ATTEMPTS", "3")
	t.Setenv("SPM_RESOLVE_INITIAL_DELAY", "30")
	t.Setenv("SPM_RESOLVE_MAX_DELAY", "10")
	cfg, err := loadSPMRetryConfig()
	if err != nil {
		t.Fatalf("unexpected config error: %v", err)
	}
	if cfg.maxAttempts != 3 || cfg.initialDelay != 10*time.Second || cfg.maxDelay != 10*time.Second {
		t.Fatalf("expected initialDelay clamped to maxDelay=10s, got %+v", cfg)
	}
}

func TestTailBufferBoundsMemoryAndIsThreadSafe(t *testing.T) {
	b := &tailBuffer{limit: 16}
	var wg sync.WaitGroup
	for i := 0; i < 4; i++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			for j := 0; j < 20; j++ {
				_, _ = b.Write([]byte(fmt.Sprintf("msg-%d-%02d\n", id, j)))
			}
		}(i)
	}
	wg.Wait()
	if len(b.String()) > 16 {
		t.Fatalf("tailBuffer exceeded limit: len=%d", len(b.String()))
	}

	b2 := &tailBuffer{limit: 10}
	_, _ = b2.Write([]byte("0123456789"))
	_, _ = b2.Write([]byte("abcdef"))
	if got := b2.String(); got != "6789abcdef" {
		t.Fatalf("unexpected tailBuffer suffix: got %q, want %q", got, "6789abcdef")
	}
}
