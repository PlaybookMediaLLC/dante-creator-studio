// Command run builds the speech-tracking benchmark against the shipping matcher (and the
// pre-rewrite matcher from git, for comparison), runs it, and writes results/.
//
//	go run run.go [-seeds 30] [-legacy f9c6c94] [-check]   # Layer A + replay Layer B fixtures
//	go run run.go -build <path>                            # just build the harness (render-audio, score-app) for ../desktop
//	go run run.go -record apple-on-device                  # Layer B: (re-)record fixtures in real time (~75 min, macOS)
//	go run run.go -record /path/to/nemotron.gguf           #   …core cases with a local transcribe.cpp model (the app's LocalSpeechEngine)
//
// -check exits non-zero if any gating case fails, for use as a CI regression gate.
// CASE=<text> limits the run to cases whose name (or fixture id) contains <text>.
package main

import (
	"bytes"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	defaultSPMMaxAttempts  = 5
	defaultSPMInitialDelay = 5
	defaultSPMMaxDelay     = 60
	maxCapturedBuildOutput = 64 * 1024
)

type spmRetryConfig struct {
	maxAttempts  int
	initialDelay time.Duration
	maxDelay     time.Duration
}

type swiftCommandRunner func(args []string, stdout, stderr io.Writer) error

var (
	execSwiftCommand swiftCommandRunner = func(args []string, stdout, stderr io.Writer) error {
		cmd := exec.Command("swift", args...)
		cmd.Stdout = stdout
		cmd.Stderr = stderr
		return cmd.Run()
	}
	sleepDuration = time.Sleep
)

func main() {
	seeds := flag.Int("seeds", 30, "Layer A seeds per case")
	legacyRef := flag.String("legacy", "f9c6c94", "git ref holding the pre-rewrite matcher")
	check := flag.Bool("check", false, "exit 1 if any gating case fails")
	buildOnly := flag.String("build", "", "only build the harness binary and copy it to this path (used by ../desktop/run.go)")
	record := flag.String("record", "", "re-record Layer B fixtures with this engine: apple-on-device or a .gguf model path")
	flag.Parse()

	here, err := os.Getwd()
	must(err)
	if _, err := os.Stat(filepath.Join(here, "Sources", "bench", "main.swift")); err != nil {
		fail("run from benchmarks/speech-tracking")
	}
	// The legacy matcher and its alignment helpers, renamed so they compile beside the current ones.
	var legacy []byte
	for _, file := range []string{"Speech/PromptMatcher.swift", "Speech/SpeechTextAlignment.swift"} {
		src, err := exec.Command("git", "-C", here, "show", *legacyRef+":Textream/TextreamiOS/"+file).Output()
		must(err)
		legacy = append(legacy, src...)
	}
	for _, name := range []string{"PromptMatcher", "SpeechTextAlignment"} {
		legacy = bytes.ReplaceAll(legacy, []byte(name), []byte("Legacy"+name))
	}
	generated := filepath.Join(here, "Sources", "bench", "Generated") // gitignored
	must(os.MkdirAll(generated, 0o755))
	must(os.WriteFile(filepath.Join(generated, "Legacy.swift"), legacy, 0o644))

	// SwiftPM package: the shipping matcher and LocalSpeechEngine are symlinked into Sources/bench.
	retryCfg, err := loadSPMRetryConfig()
	must(err)
	cachePath, err := loadSPMCachePath()
	must(err)
	must(resolveAndBuildSwiftPackage(here, cachePath, retryCfg))
	bin := filepath.Join(here, ".build", "release", "bench")
	if *buildOnly != "" {
		must(os.MkdirAll(filepath.Dir(*buildOnly), 0o755))
		must(exec.Command("cp", bin, *buildOnly).Run())
		// The binary loads CTranscribe.framework from next to itself (@loader_path).
		framework := filepath.Join(filepath.Dir(bin), "CTranscribe.framework")
		dest := filepath.Join(filepath.Dir(*buildOnly), "CTranscribe.framework")
		must(os.RemoveAll(dest))
		must(exec.Command("cp", "-R", framework, dest).Run())
		return
	}

	if *record != "" {
		cmd := exec.Command(bin, "record-audio", here, *record)
		cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
		must(cmd.Run())
	}

	failed := false
	for _, layer := range []struct{ name, mode string }{{"", ""}, {"audio-", "score-audio"}} {
		for _, matcher := range []string{"legacy", "current"} {
			args := []string{here, strconv.Itoa(*seeds)}
			if layer.mode != "" {
				args = []string{layer.mode, here}
			}
			cmd := exec.Command(bin, args...)
			cmd.Env = append(os.Environ(), "MATCHER="+matcher)
			cmd.Stderr = os.Stderr
			out, err := cmd.Output()
			must(err)
			must(os.WriteFile(filepath.Join(here, "results", layer.name+matcher+".md"), out, 0o644))
			if matcher == "current" {
				os.Stdout.Write(out)
				failed = failed || strings.Contains(string(out), "❌")
			}
		}
	}

	if *check && failed {
		fail("gating cases failed; see results/current.md and results/audio-current.md")
	}
}

func loadSPMRetryConfig() (spmRetryConfig, error) {
	maxAttempts, err := parseEnvInt("SPM_RESOLVE_MAX_ATTEMPTS", defaultSPMMaxAttempts, 1)
	if err != nil {
		return spmRetryConfig{}, err
	}
	initialDelaySec, err := parseEnvInt("SPM_RESOLVE_INITIAL_DELAY", defaultSPMInitialDelay, 0)
	if err != nil {
		return spmRetryConfig{}, err
	}
	maxDelaySec, err := parseEnvInt("SPM_RESOLVE_MAX_DELAY", defaultSPMMaxDelay, 0)
	if err != nil {
		return spmRetryConfig{}, err
	}
	if maxDelaySec > 0 && initialDelaySec > maxDelaySec {
		initialDelaySec = maxDelaySec
	}
	return spmRetryConfig{
		maxAttempts:  maxAttempts,
		initialDelay: time.Duration(initialDelaySec) * time.Second,
		maxDelay:     time.Duration(maxDelaySec) * time.Second,
	}, nil
}

func parseEnvInt(name string, defaultVal, minVal int) (int, error) {
	raw := strings.TrimSpace(os.Getenv(name))
	if raw == "" {
		return defaultVal, nil
	}
	for i := 0; i < len(raw); i++ {
		if raw[i] < '0' || raw[i] > '9' {
			return 0, fmt.Errorf("%s must be an integer >= %d (got %q)", name, minVal, raw)
		}
	}
	v, err := strconv.Atoi(raw)
	if err != nil || v < minVal {
		return 0, fmt.Errorf("%s must be an integer >= %d (got %q)", name, minVal, raw)
	}
	return v, nil
}

func loadSPMCachePath() (string, error) {
	raw := strings.TrimSpace(os.Getenv("SPM_CACHE_PATH"))
	if raw == "" {
		return "", nil
	}
	if !isSafeCachePath(raw) {
		return "", fmt.Errorf("SPM_CACHE_PATH must be a safe, non-root directory path (got %q)", raw)
	}
	return strings.TrimRight(raw, "/"), nil
}

func isSafeCachePath(raw string) bool {
	if raw == "" || strings.HasPrefix(raw, "-") || strings.Contains(raw, "//") {
		return false
	}
	trimmed := strings.TrimRight(raw, "/")
	if trimmed == "" {
		return false
	}
	for _, seg := range strings.Split(trimmed, "/") {
		if seg == "." || seg == ".." {
			return false
		}
	}
	switch trimmed {
	case "/", ".", "..", "/tmp", "/var", "/private/tmp", "/private/var", "/Users", "/home":
		return false
	}
	if home := strings.TrimSpace(os.Getenv("HOME")); home != "" {
		for strings.Contains(home, "//") {
			home = strings.ReplaceAll(home, "//", "/")
		}
		home = strings.TrimRight(home, "/")
		if home != "" && trimmed == home {
			return false
		}
	}
	if strings.HasPrefix(trimmed, "/") && strings.Count(trimmed, "/") < 2 {
		return false
	}
	return true
}

func swiftPackageArgs(base []string, pkgDir, cachePath string) []string {
	args := append([]string{}, base...)
	args = append(args, "--package-path", pkgDir)
	if cachePath != "" {
		args = append(args, "--cache-path", cachePath)
	}
	return args
}

func shouldClearArtifactsBeforeRetry(attempt, maxAttempts int) bool {
	return attempt == 2 || (attempt == 1 && maxAttempts == 2)
}

func clearSwiftPMArtifacts(pkgDir, cachePath string) {
	for _, target := range []string{
		filepath.Join(pkgDir, ".build", "artifacts"),
		filepath.Join(pkgDir, ".build", "checkouts"),
		filepath.Join(pkgDir, ".build", "workspace-state.json"),
	} {
		_ = os.RemoveAll(target)
	}
	if cachePath != "" && isSafeCachePath(cachePath) {
		_ = os.RemoveAll(cachePath)
	}
}

func nextBackoffDelay(current, maxDelay time.Duration) time.Duration {
	if current <= 0 {
		return 0
	}
	next := current * 2
	if maxDelay > 0 && next > maxDelay {
		return maxDelay
	}
	return next
}

func isTransientSwiftPMDownloadError(output string) bool {
	lower := strings.ToLower(output)
	for _, needle := range []string{
		"failed downloading",
		"badresponsestatuscode(",
		"downloaderror(",
		"could not resolve package dependencies",
		"the request timed out",
		"connection reset by peer",
		"nsurlerrordomain",
		"network connection was lost",
		"temporarily unavailable",
	} {
		if strings.Contains(lower, needle) {
			return true
		}
	}
	return false
}

func resolveAndBuildSwiftPackage(pkgDir, cachePath string, cfg spmRetryConfig) error {
	// Step 1: Resolve dependencies & remote binary targets with exponential backoff.
	// GitHub release asset downloads (e.g. TranscribeCpp.xcframework.zip) can intermittently
	// return HTTP 618 (jwt:expired) or transient CDN timeouts; each retry requests a fresh URL.
	resolveArgs := swiftPackageArgs([]string{"package", "resolve"}, pkgDir, cachePath)
	delay := cfg.initialDelay
	for attempt := 1; attempt <= cfg.maxAttempts; attempt++ {
		if cachePath != "" {
			if err := os.MkdirAll(cachePath, 0o755); err != nil {
				return err
			}
		}
		fmt.Fprintf(os.Stderr, "[speech-tracking] Attempt %d/%d: resolving SwiftPM dependencies\n", attempt, cfg.maxAttempts)
		err := execSwiftCommand(resolveArgs, os.Stderr, os.Stderr)
		if err == nil {
			break
		}
		if attempt >= cfg.maxAttempts {
			return fmt.Errorf("swift package resolve failed after %d attempts: %w", cfg.maxAttempts, err)
		}
		fmt.Fprintf(os.Stderr, "[speech-tracking] WARNING: swift package resolve failed on attempt %d/%d (%v)\n", attempt, cfg.maxAttempts, err)
		if shouldClearArtifactsBeforeRetry(attempt, cfg.maxAttempts) {
			fmt.Fprintln(os.Stderr, "[speech-tracking] Clearing cached SwiftPM state before retry")
			clearSwiftPMArtifacts(pkgDir, cachePath)
		}
		if delay > 0 {
			fmt.Fprintf(os.Stderr, "[speech-tracking] Waiting %s before retry %d/%d...\n", delay, attempt+1, cfg.maxAttempts)
			sleepDuration(delay)
			delay = nextBackoffDelay(delay, cfg.maxDelay)
		}
	}

	// Step 2: Build the release harness. Fail fast on Swift compiler errors, but still retry
	// if SwiftPM triggers a deferred binary artifact download that hits a transient error.
	buildArgs := swiftPackageArgs([]string{"build", "-c", "release"}, pkgDir, cachePath)
	delay = cfg.initialDelay
	for attempt := 1; attempt <= cfg.maxAttempts; attempt++ {
		if cachePath != "" {
			if err := os.MkdirAll(cachePath, 0o755); err != nil {
				return err
			}
		}
		buf := &tailBuffer{limit: maxCapturedBuildOutput}
		out := io.MultiWriter(os.Stderr, buf)
		err := execSwiftCommand(buildArgs, out, out)
		if err == nil {
			return nil
		}
		if !isTransientSwiftPMDownloadError(buf.String()) {
			return fmt.Errorf("swift build failed: %w", err)
		}
		if attempt >= cfg.maxAttempts {
			return fmt.Errorf("swift build failed after %d attempts: %w", cfg.maxAttempts, err)
		}
		fmt.Fprintf(os.Stderr, "[speech-tracking] WARNING: swift build hit a transient SwiftPM download failure on attempt %d/%d (%v)\n", attempt, cfg.maxAttempts, err)
		if shouldClearArtifactsBeforeRetry(attempt, cfg.maxAttempts) {
			fmt.Fprintln(os.Stderr, "[speech-tracking] Clearing cached SwiftPM state before retry")
			clearSwiftPMArtifacts(pkgDir, cachePath)
		}
		if delay > 0 {
			fmt.Fprintf(os.Stderr, "[speech-tracking] Waiting %s before build retry %d/%d...\n", delay, attempt+1, cfg.maxAttempts)
			sleepDuration(delay)
			delay = nextBackoffDelay(delay, cfg.maxDelay)
		}
	}
	return nil
}

type tailBuffer struct {
	mu    sync.Mutex
	limit int
	data  []byte
}

func (b *tailBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.limit <= 0 {
		return len(p), nil
	}
	if len(p) >= b.limit {
		b.data = append(b.data[:0], p[len(p)-b.limit:]...)
		return len(p), nil
	}
	if overflow := len(b.data) + len(p) - b.limit; overflow > 0 {
		b.data = append(b.data[:0], b.data[overflow:]...)
	}
	b.data = append(b.data, p...)
	return len(p), nil
}

func (b *tailBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return string(b.data)
}

func must(err error) {
	if err != nil {
		var ee *exec.ExitError
		if errors.As(err, &ee) && len(ee.Stderr) > 0 {
			fail(string(ee.Stderr))
		}
		fail(err.Error())
	}
}

func fail(msg string) {
	fmt.Fprintln(os.Stderr, msg)
	os.Exit(1)
}
