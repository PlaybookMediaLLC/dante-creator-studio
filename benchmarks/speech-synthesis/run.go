package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"time"
)

type FluidAudioForkSpec struct {
	Repository           string   `json:"repository"`
	Branch               string   `json:"branch"`
	Revision             string   `json:"revision"`
	ExcludedResources    []string `json:"excluded_resources"`
	ExcludedCapabilities []string `json:"excluded_capabilities"`
}

type DomainSpec struct {
	ID                  string   `json:"id"`
	Title               string   `json:"title"`
	CurrentStack        string   `json:"current_production_stack"`
	EvaluatedCandidates []string `json:"evaluated_fluidaudio_candidates"`
	RejectedCandidates  []string `json:"rejected_candidates,omitempty"`
	Decision            string   `json:"decision"`
	Status              string   `json:"status"`
	FixtureSourceDir    string   `json:"fixture_source_dir"`
	RequiredFixtures    []string `json:"required_fixtures"`
	Metrics             []string `json:"metrics"`
	PromotionGates      []string `json:"promotion_gates"`
}

type EvaluationMatrix struct {
	SchemaVersion           string             `json:"schema_version"`
	Epic                    string             `json:"epic"`
	Issue                   string             `json:"issue"`
	ADR                     string             `json:"adr"`
	FluidAudioFork          FluidAudioForkSpec `json:"fluidaudio_fork"`
	ZeroProdReplacements106 bool               `json:"zero_production_replacements_in_issue_106"`
	Domains                 []DomainSpec       `json:"domains"`
}

type DomainAuditResult struct {
	ID                  string   `json:"id"`
	Decision            string   `json:"decision"`
	Status              string   `json:"status"`
	FixturesVerified    int      `json:"fixtures_verified"`
	FixturesMissing     []string `json:"fixtures_missing,omitempty"`
	EvaluatedCandidates int      `json:"evaluated_candidates"`
	GPLOrCloningSafe    bool     `json:"gpl_or_cloning_safe"`
}

type EvaluationReport struct {
	Mode                        string              `json:"mode"`
	HostOS                      string              `json:"host_os"`
	HostArch                    string              `json:"host_arch"`
	MatrixSchemaVersion         string              `json:"matrix_schema_version"`
	FluidAudioRevision          string              `json:"fluidaudio_revision"`
	PackagePinMatches           bool                `json:"package_pin_matches"`
	Swift62PinMatches           bool                `json:"swift_62_pin_matches"`
	LuxTTSResourceExcluded      bool                `json:"luxtts_resource_excluded"`
	ADRPresent                  bool                `json:"adr_present"`
	ZeroProductionReplacements  bool                `json:"zero_production_replacements"`
	TotalSpeechTrackingFixtures int                 `json:"total_speech_tracking_fixtures"`
	Domains                     []DomainAuditResult `json:"domains"`
	Errors                      []string            `json:"errors,omitempty"`
	Passed                      bool                `json:"passed"`
	DurationMs                  float64             `json:"duration_ms"`
	Note                        string              `json:"note,omitempty"`
}

type MicroReport struct {
	Mode               string  `json:"mode"`
	HostOS             string  `json:"host_os"`
	HostArch           string  `json:"host_arch"`
	CatalogSyncOK      bool    `json:"catalog_sync_ok"`
	EvaluationMatrixOK bool    `json:"evaluation_matrix_ok"`
	SwiftTestsRan      bool    `json:"swift_tests_ran"`
	SwiftTestsPassed   bool    `json:"swift_tests_passed"`
	DurationMs         float64 `json:"duration_ms"`
	Note               string  `json:"note,omitempty"`
}

func repoRoot() string {
	wd, err := os.Getwd()
	if err != nil {
		fmt.Fprintf(os.Stderr, "getwd failed: %v\n", err)
		os.Exit(1)
	}
	dir := wd
	for {
		if _, err := os.Stat(filepath.Join(dir, "AGENTS.md")); err == nil {
			return dir
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			return wd
		}
		dir = parent
	}
}

func isHexSHA40(s string) bool {
	if len(s) != 40 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return false
		}
	}
	return true
}

func isPathContainedWithin(root, candidate string) bool {
	absRoot, err1 := filepath.Abs(root)
	absCand, err2 := filepath.Abs(candidate)
	if err1 != nil || err2 != nil {
		return false
	}
	rel, err := filepath.Rel(absRoot, absCand)
	if err != nil {
		return false
	}
	if rel == "." || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return false
	}
	return true
}

func isSafeSingleSegmentName(name string) bool {
	if name == "" || name == "." || name == ".." {
		return false
	}
	if strings.ContainsAny(name, `/\`) {
		return false
	}
	return true
}

func loadAndAuditMatrix(root string, matrixPath string) (EvaluationReport, error) {
	start := time.Now()
	report := EvaluationReport{
		Mode:     "evaluate",
		HostOS:   runtime.GOOS,
		HostArch: runtime.GOARCH,
	}

	if matrixPath == "" {
		matrixPath = filepath.Join(root, "benchmarks", "speech-synthesis", "fixtures", "evaluation_matrix.json")
	}
	raw, err := os.ReadFile(matrixPath)
	if err != nil {
		return report, fmt.Errorf("read evaluation matrix: %w", err)
	}

	var matrix EvaluationMatrix
	if err := json.Unmarshal(raw, &matrix); err != nil {
		return report, fmt.Errorf("parse evaluation matrix: %w", err)
	}

	report.MatrixSchemaVersion = matrix.SchemaVersion
	report.FluidAudioRevision = matrix.FluidAudioFork.Revision
	report.ZeroProductionReplacements = matrix.ZeroProdReplacements106

	var errs []string
	if !matrix.ZeroProdReplacements106 {
		errs = append(errs, "zero_production_replacements_in_issue_106 must be true")
	}

	validSHA := isHexSHA40(matrix.FluidAudioFork.Revision)
	if !validSHA {
		errs = append(errs, fmt.Sprintf("invalid 40-char lowercase hex FluidAudio revision: %q", matrix.FluidAudioFork.Revision))
	}

	// Verify BOTH Package.swift AND Package@swift-6.2.swift pin the exact FluidAudio revision.
	pkgPath := filepath.Join(root, "Textream", "Vendor", "DanteSynthesisKit", "Package.swift")
	if validSHA {
		if pkgBytes, err := os.ReadFile(pkgPath); err == nil {
			report.PackagePinMatches = strings.Contains(string(pkgBytes), `revision: "`+matrix.FluidAudioFork.Revision+`"`)
		}
		if !report.PackagePinMatches {
			errs = append(errs, "Package.swift FluidAudio revision pin mismatch")
		}

		pkg62Path := filepath.Join(root, "Textream", "Vendor", "DanteSynthesisKit", "Package@swift-6.2.swift")
		if pkg62Bytes, err := os.ReadFile(pkg62Path); err == nil {
			report.Swift62PinMatches = strings.Contains(string(pkg62Bytes), `revision: "`+matrix.FluidAudioFork.Revision+`"`)
		}
		if !report.Swift62PinMatches {
			errs = append(errs, "Package@swift-6.2.swift FluidAudio revision pin mismatch")
		}
	}

	for _, ex := range matrix.FluidAudioFork.ExcludedResources {
		if ex == "LuxTtsG2pResources" {
			report.LuxTTSResourceExcluded = true
			break
		}
	}
	if !report.LuxTTSResourceExcluded {
		errs = append(errs, "fluidaudio_fork.excluded_resources must contain LuxTtsG2pResources")
	}

	// Verify ADR path is non-empty, contained within repo root, and a regular file.
	trimmedADR := strings.TrimSpace(matrix.ADR)
	if trimmedADR != "" {
		adrPath := filepath.Join(root, filepath.FromSlash(trimmedADR))
		if isPathContainedWithin(root, adrPath) {
			if st, err := os.Stat(adrPath); err == nil && st.Mode().IsRegular() {
				report.ADRPresent = true
			}
		}
	}
	if !report.ADRPresent {
		errs = append(errs, fmt.Sprintf("adr file missing or invalid: %q", matrix.ADR))
	}

	// Count total real speech-tracking fixtures available for cross-domain benchmarking.
	stFixturesDir := filepath.Join(root, "benchmarks", "speech-tracking", "fixtures")
	if entries, err := os.ReadDir(stFixturesDir); err == nil {
		for _, e := range entries {
			if e.IsDir() {
				report.TotalSpeechTrackingFixtures++
			}
		}
	}

	requiredDomains := map[string]bool{
		"asr":         false,
		"vad":         false,
		"diarization": false,
		"aec":         false,
		"tts":         false,
	}
	forbiddenTokens := []string{"luxtts", "espeak", "gpl", "agpl", "lgpl", "cc-by-sa", "cloning"}

	seenDomains := map[string]bool{}
	for _, d := range matrix.Domains {
		if _, known := requiredDomains[d.ID]; !known {
			errs = append(errs, fmt.Sprintf("unknown evaluation domain: %q", d.ID))
		} else if seenDomains[d.ID] {
			errs = append(errs, fmt.Sprintf("duplicate evaluation domain: %q", d.ID))
		} else {
			requiredDomains[d.ID] = true
			seenDomains[d.ID] = true
		}

		res := DomainAuditResult{
			ID:                  d.ID,
			Decision:            d.Decision,
			Status:              d.Status,
			EvaluatedCandidates: len(d.EvaluatedCandidates),
			GPLOrCloningSafe:    true,
		}

		if d.Decision != "Retain" && d.Decision != "Extend" {
			errs = append(errs, fmt.Sprintf("domain %q has disallowed decision %q (must be Retain or Extend in #106)", d.ID, d.Decision))
		}
		if len(d.EvaluatedCandidates) == 0 {
			errs = append(errs, fmt.Sprintf("domain %q has empty evaluated_fluidaudio_candidates", d.ID))
		}
		for _, cand := range d.EvaluatedCandidates {
			low := strings.ToLower(cand)
			for _, tok := range forbiddenTokens {
				if strings.Contains(low, tok) {
					res.GPLOrCloningSafe = false
					errs = append(errs, fmt.Sprintf("domain %q evaluated candidate %q violates copyleft/cloning exclusion (%s)", d.ID, cand, tok))
				}
			}
		}

		if len(d.RequiredFixtures) == 0 {
			errs = append(errs, fmt.Sprintf("domain %q has empty required_fixtures", d.ID))
		}
		trimmedFixtureDir := strings.TrimSpace(d.FixtureSourceDir)
		baseDir := filepath.Join(root, filepath.FromSlash(trimmedFixtureDir))
		baseDirSafe := trimmedFixtureDir != "" && isPathContainedWithin(root, baseDir)
		if !baseDirSafe {
			errs = append(errs, fmt.Sprintf("domain %q has invalid fixture_source_dir %q", d.ID, d.FixtureSourceDir))
		}

		for _, fx := range d.RequiredFixtures {
			if !isSafeSingleSegmentName(fx) {
				res.FixturesMissing = append(res.FixturesMissing, fx)
				errs = append(errs, fmt.Sprintf("domain %q has unsafe fixture name %q", d.ID, fx))
				continue
			}
			if !baseDirSafe {
				res.FixturesMissing = append(res.FixturesMissing, fx)
				continue
			}
			fxPath := filepath.Join(baseDir, fx)
			if st, err := os.Stat(fxPath); err == nil && st.IsDir() {
				res.FixturesVerified++
			} else {
				res.FixturesMissing = append(res.FixturesMissing, fx)
				errs = append(errs, fmt.Sprintf("domain %q missing fixture %q", d.ID, fx))
			}
		}
		report.Domains = append(report.Domains, res)
	}

	var missingDomains []string
	for id, seen := range requiredDomains {
		if !seen {
			missingDomains = append(missingDomains, id)
		}
	}
	sort.Strings(missingDomains)
	if len(missingDomains) > 0 {
		errs = append(errs, "missing required evaluation domains: "+strings.Join(missingDomains, ", "))
	}

	report.Errors = errs
	report.Passed = len(errs) == 0
	if runtime.GOOS != "darwin" || runtime.GOARCH != "arm64" {
		report.Note = "Linux/non-arm64 host verified matrix schema, fixture integrity, license exclusions, and Package.swift / Package@swift-6.2.swift pin parity; Core ML RTF/TTFA/RSS measurements require Apple Silicon hardware mode."
	}

	report.DurationMs = float64(time.Since(start).Microseconds()) / 1000.0
	return report, nil
}

func emitJSON(v any) int {
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		fmt.Fprintf(os.Stderr, "json marshal failed: %v\n", err)
		return 1
	}
	fmt.Println(string(data))
	return 0
}

func runMicro(root string, matrixPath string, check bool, skipSwift bool) int {
	start := time.Now()
	report := MicroReport{
		Mode:     "micro",
		HostOS:   runtime.GOOS,
		HostArch: runtime.GOARCH,
	}

	// 1. Deterministic lockstep catalog & license compliance check.
	syncCmd := exec.Command("python3", "-B", filepath.Join(root, "scripts", "verify_synthesis_catalog_sync.py"))
	syncCmd.Dir = root
	syncOut, syncErr := syncCmd.CombinedOutput()
	if syncErr != nil {
		fmt.Fprintf(os.Stderr, "catalog sync failed:\n%s\n", string(syncOut))
		report.CatalogSyncOK = false
		report.DurationMs = float64(time.Since(start).Microseconds()) / 1000.0
		_ = emitJSON(report)
		return 1
	}
	report.CatalogSyncOK = true

	// 2. Deterministic multi-capability evaluation matrix & fixture integrity audit (#106).
	evalReport, evalErr := loadAndAuditMatrix(root, matrixPath)
	if evalErr != nil || !evalReport.Passed {
		if evalErr != nil {
			fmt.Fprintf(os.Stderr, "evaluation matrix audit error: %v\n", evalErr)
		} else {
			fmt.Fprintf(os.Stderr, "evaluation matrix audit failed: %s\n", strings.Join(evalReport.Errors, "; "))
		}
		report.EvaluationMatrixOK = false
		report.DurationMs = float64(time.Since(start).Microseconds()) / 1000.0
		_ = emitJSON(report)
		return 1
	}
	report.EvaluationMatrixOK = true

	// 3. Run DanteSynthesisKit Swift unit tests when on macOS with `swift` toolchain (unless skipped).
	if runtime.GOOS == "darwin" && !skipSwift {
		if _, err := exec.LookPath("swift"); err == nil {
			report.SwiftTestsRan = true
			kitPath := filepath.Join(root, "Textream", "Vendor", "DanteSynthesisKit")
			cachePath := strings.TrimSpace(os.Getenv("SPM_CACHE_PATH"))
			resolveScript := filepath.Join(root, "Textream", "scripts", "resolve-spm.sh")
			if _, statErr := os.Stat(resolveScript); statErr == nil {
				resolveArgs := []string{resolveScript, "--package-path", kitPath}
				if cachePath != "" {
					resolveArgs = append(resolveArgs, "--cache-path", cachePath)
				}
				resolveCmd := exec.Command("/bin/bash", resolveArgs...)
				resolveCmd.Dir = root
				if resolveOut, resolveErr := resolveCmd.CombinedOutput(); resolveErr != nil {
					fmt.Fprintf(os.Stderr, "resolve-spm.sh DanteSynthesisKit failed:\n%s\n", string(resolveOut))
					report.SwiftTestsPassed = false
					report.DurationMs = float64(time.Since(start).Microseconds()) / 1000.0
					_ = emitJSON(report)
					return 1
				}
			}
			testArgs := []string{"test", "--package-path", kitPath}
			if cachePath != "" {
				testArgs = append(testArgs, "--cache-path", cachePath)
			}
			cmd := exec.Command("swift", testArgs...)
			cmd.Dir = root
			out, err := cmd.CombinedOutput()
			if err != nil {
				fmt.Fprintf(os.Stderr, "swift test DanteSynthesisKit failed:\n%s\n", string(out))
				report.SwiftTestsPassed = false
				report.DurationMs = float64(time.Since(start).Microseconds()) / 1000.0
				_ = emitJSON(report)
				return 1
			}
			report.SwiftTestsPassed = true
		} else {
			report.Note = "swift CLI not found on darwin host"
		}
	} else if skipSwift {
		report.Note = "Swift package tests skipped via -skip-swift; verified via ci-apple.yml on macos-26."
	} else {
		report.Note = "Swift package tests require macOS/Xcode 26; verified via ci-apple.yml on macos-26."
	}

	report.DurationMs = float64(time.Since(start).Microseconds()) / 1000.0
	if rc := emitJSON(report); rc != 0 {
		return rc
	}
	if check {
		if !report.CatalogSyncOK || !report.EvaluationMatrixOK {
			return 1
		}
		if runtime.GOOS == "darwin" && !skipSwift && !report.SwiftTestsPassed {
			return 1
		}
	}
	return 0
}

func runEvaluate(root string, matrixPath string, check bool) int {
	report, err := loadAndAuditMatrix(root, matrixPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "evaluate failed: %v\n", err)
		return 1
	}
	if rc := emitJSON(report); rc != 0 {
		return rc
	}
	if check && !report.Passed {
		return 1
	}
	return 0
}

func runHardware(root string, matrixPath string, check bool, skipSwift bool) int {
	if runtime.GOOS != "darwin" || runtime.GOARCH != "arm64" {
		fmt.Fprintf(os.Stderr, "hardware mode requires Apple Silicon macOS (got %s/%s); run `go run run.go -check micro` or `go run run.go -check evaluate` on CI VMs.\n", runtime.GOOS, runtime.GOARCH)
		if check {
			return 2
		}
		return 0
	}
	homeDir, err := os.UserHomeDir()
	if err != nil {
		homeDir = "."
	}
	modelsDir := filepath.Join(homeDir, "Library", "Application Support", "Dante for Creators", "SynthesisModels")
	fmt.Fprintln(os.Stderr, "Hardware FluidAudio multi-capability & Kokoro Core ML soak harness (ADR-015 / #106):")
	fmt.Fprintf(os.Stderr, "  - Model root: %s\n", modelsDir)
	fmt.Fprintln(os.Stderr, "  - Required graduation thresholds: RTF < 1.0, cold TTFA < 1500 ms, warm TTFA < 350 ms, peak RSS delta <= 450 MB, 100/100 crash-free soak.")
	if check {
		// Fail closed until an automated Core ML RTF/TTFA/RSS/100-pass soak executable enforces all thresholds.
		fmt.Fprintln(os.Stderr, "hardware -check fails closed (exit 2): automated Core ML RTF/TTFA/RSS 100-pass soak enforcement is not yet wired into run.go; run `go run run.go -check micro` or `go run run.go -check evaluate` on CI.")
		return 2
	}
	return runMicro(root, matrixPath, false, skipSwift)
}

func main() {
	checkFlag := flag.Bool("check", false, "enforce exit code on benchmark gate failures")
	matrixFlag := flag.String("matrix", "", "optional path to evaluation_matrix.json override")
	skipSwiftFlag := flag.Bool("skip-swift", false, "skip running `swift test` inside micro mode")
	flag.Parse()

	mode := "micro"
	if flag.NArg() > 0 {
		mode = flag.Arg(0)
	}

	root := repoRoot()
	switch mode {
	case "micro":
		os.Exit(runMicro(root, *matrixFlag, *checkFlag, *skipSwiftFlag))
	case "evaluate":
		os.Exit(runEvaluate(root, *matrixFlag, *checkFlag))
	case "hardware":
		os.Exit(runHardware(root, *matrixFlag, *checkFlag, *skipSwiftFlag))
	default:
		fmt.Fprintf(os.Stderr, "usage: go run run.go [-check] [-matrix path] [-skip-swift] [micro|evaluate|hardware]\n")
		os.Exit(2)
	}
}
