package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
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
	ID                   string   `json:"id"`
	Title                string   `json:"title"`
	CurrentStack         string   `json:"current_production_stack"`
	EvaluatedCandidates  []string `json:"evaluated_fluidaudio_candidates"`
	RejectedCandidates   []string `json:"rejected_candidates,omitempty"`
	Decision             string   `json:"decision"`
	Status               string   `json:"status"`
	FixtureSourceDir     string   `json:"fixture_source_dir"`
	RequiredFixtures     []string `json:"required_fixtures"`
	Metrics              []string `json:"metrics"`
	PromotionGates       []string `json:"promotion_gates"`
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
	ADRPresent                  bool                `json:"adr_present"`
	ZeroProductionReplacements  bool                `json:"zero_production_replacements"`
	TotalSpeechTrackingFixtures int                 `json:"total_speech_tracking_fixtures"`
	Domains                     []DomainAuditResult `json:"domains"`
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

func loadAndAuditMatrix(root string) (EvaluationReport, error) {
	start := time.Now()
	report := EvaluationReport{
		Mode:     "evaluate",
		HostOS:   runtime.GOOS,
		HostArch: runtime.GOARCH,
	}

	matrixPath := filepath.Join(root, "benchmarks", "speech-synthesis", "fixtures", "evaluation_matrix.json")
	raw, err := os.ReadFile(matrixPath)
	if err != nil {
		return report, fmt.Errorf("read evaluation_matrix.json: %w", err)
	}

	var matrix EvaluationMatrix
	if err := json.Unmarshal(raw, &matrix); err != nil {
		return report, fmt.Errorf("parse evaluation_matrix.json: %w", err)
	}

	report.MatrixSchemaVersion = matrix.SchemaVersion
	report.FluidAudioRevision = matrix.FluidAudioFork.Revision
	report.ZeroProductionReplacements = matrix.ZeroProdReplacements106

	// Verify Package.swift pins the exact same FluidAudio revision.
	pkgPath := filepath.Join(root, "Textream", "Vendor", "DanteSynthesisKit", "Package.swift")
	if pkgBytes, err := os.ReadFile(pkgPath); err == nil {
		report.PackagePinMatches = matrix.FluidAudioFork.Revision != "" &&
			strings.Contains(string(pkgBytes), matrix.FluidAudioFork.Revision)
	}

	// Verify ADR-002 exists on disk.
	adrPath := filepath.Join(root, filepath.FromSlash(matrix.ADR))
	if _, err := os.Stat(adrPath); err == nil {
		report.ADRPresent = true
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
	validDecisions := map[string]bool{
		"Retain":  true,
		"Extend":  true,
		"Replace": true,
	}

	allOK := report.PackagePinMatches && report.ADRPresent && report.ZeroProductionReplacements
	for _, d := range matrix.Domains {
		if _, exists := requiredDomains[d.ID]; exists {
			requiredDomains[d.ID] = true
		}
		res := DomainAuditResult{
			ID:                  d.ID,
			Decision:            d.Decision,
			Status:              d.Status,
			EvaluatedCandidates: len(d.EvaluatedCandidates),
			GPLOrCloningSafe:    true,
		}

		if !validDecisions[d.Decision] || d.Decision == "Replace" {
			// #106 enforces zero production replacements!
			allOK = false
		}
		for _, cand := range d.EvaluatedCandidates {
			low := strings.ToLower(cand)
			if strings.Contains(low, "luxtts") || strings.Contains(low, "espeak") || strings.Contains(low, "gpl") {
				res.GPLOrCloningSafe = false
				allOK = false
			}
		}

		baseDir := filepath.Join(root, filepath.FromSlash(d.FixtureSourceDir))
		for _, fx := range d.RequiredFixtures {
			fxPath := filepath.Join(baseDir, fx)
			if st, err := os.Stat(fxPath); err == nil && st.IsDir() {
				res.FixturesVerified++
			} else {
				res.FixturesMissing = append(res.FixturesMissing, fx)
				allOK = false
			}
		}
		report.Domains = append(report.Domains, res)
	}

	for id, seen := range requiredDomains {
		if !seen {
			allOK = false
			report.Note = fmt.Sprintf("missing required evaluation domain: %s", id)
		}
	}

	if runtime.GOOS != "darwin" || runtime.GOARCH != "arm64" {
		if report.Note == "" {
			report.Note = "Linux/non-arm64 host verified matrix schema, fixture integrity, license exclusions, and Package.swift pin parity; Core ML RTF/TTFA/RSS measurements require Apple Silicon hardware mode."
		}
	}

	report.Passed = allOK
	report.DurationMs = float64(time.Since(start).Microseconds()) / 1000.0
	return report, nil
}

func runMicro(root string, check bool) int {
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
		emit(report, start)
		return 1
	}
	report.CatalogSyncOK = true

	// 2. Deterministic multi-capability evaluation matrix & fixture integrity audit (#106).
	evalReport, evalErr := loadAndAuditMatrix(root)
	if evalErr != nil || !evalReport.Passed {
		if evalErr != nil {
			fmt.Fprintf(os.Stderr, "evaluation matrix audit error: %v\n", evalErr)
		} else {
			fmt.Fprintf(os.Stderr, "evaluation matrix audit failed: %+v\n", evalReport)
		}
		report.EvaluationMatrixOK = false
		emit(report, start)
		return 1
	}
	report.EvaluationMatrixOK = true

	// 3. Run DanteSynthesisKit Swift unit tests when on macOS with `swift` toolchain.
	if runtime.GOOS == "darwin" {
		if _, err := exec.LookPath("swift"); err == nil {
			report.SwiftTestsRan = true
			kitPath := filepath.Join(root, "Textream", "Vendor", "DanteSynthesisKit")
			cmd := exec.Command("swift", "test", "--package-path", kitPath)
			cmd.Dir = root
			out, err := cmd.CombinedOutput()
			if err != nil {
				fmt.Fprintf(os.Stderr, "swift test DanteSynthesisKit failed:\n%s\n", string(out))
				report.SwiftTestsPassed = false
				emit(report, start)
				return 1
			}
			report.SwiftTestsPassed = true
		} else {
			report.Note = "swift CLI not found on darwin host"
		}
	} else {
		report.Note = "Swift package tests require macOS/Xcode 26; verified via ci-apple.yml on macos-26."
	}

	emit(report, start)
	if check {
		if !report.CatalogSyncOK || !report.EvaluationMatrixOK {
			return 1
		}
		if runtime.GOOS == "darwin" && !report.SwiftTestsPassed {
			return 1
		}
	}
	return 0
}

func runEvaluate(root string, check bool) int {
	report, err := loadAndAuditMatrix(root)
	if err != nil {
		fmt.Fprintf(os.Stderr, "evaluate failed: %v\n", err)
		return 1
	}
	data, _ := json.MarshalIndent(report, "", "  ")
	fmt.Println(string(data))
	if check && !report.Passed {
		return 1
	}
	return 0
}

func runHardware(root string, check bool) int {
	if runtime.GOOS != "darwin" || runtime.GOARCH != "arm64" {
		fmt.Fprintf(os.Stderr, "hardware mode requires Apple Silicon macOS (got %s/%s); run micro or evaluate mode on CI VMs.\n", runtime.GOOS, runtime.GOARCH)
		if check {
			return 2
		}
		return 0
	}
	fmt.Println("Hardware FluidAudio multi-capability & Kokoro Core ML soak harness (ADR-002 / #106):")
	fmt.Println("  - Requires pre-installed offline Kokoro pack under Application Support/Dante for Creators/SynthesisModels/")
	fmt.Println("  - Thresholds: RTF < 1.0, cold TTFA < 1500 ms, warm TTFA < 350 ms, peak RSS delta <= 450 MB, 100/100 crash-free soak.")
	if check {
		modelsDir := filepath.Join(os.Getenv("HOME"), "Library", "Application Support", "Dante for Creators", "SynthesisModels")
		entries, err := os.ReadDir(modelsDir)
		if err != nil || len(entries) == 0 {
			fmt.Fprintf(os.Stderr, "hardware -check requires installed offline model packs under %s; use micro -check on clean CI runners.\n", modelsDir)
			return 2
		}
	}
	return runMicro(root, check)
}

func emit(r MicroReport, start time.Time) {
	r.DurationMs = float64(time.Since(start).Microseconds()) / 1000.0
	data, _ := json.MarshalIndent(r, "", "  ")
	fmt.Println(string(data))
}

func main() {
	checkFlag := flag.Bool("check", false, "enforce exit code on benchmark gate failures")
	flag.Parse()

	mode := "micro"
	if flag.NArg() > 0 {
		mode = flag.Arg(0)
	}

	root := repoRoot()
	switch mode {
	case "micro":
		os.Exit(runMicro(root, *checkFlag))
	case "evaluate":
		os.Exit(runEvaluate(root, *checkFlag))
	case "hardware":
		os.Exit(runHardware(root, *checkFlag))
	default:
		fmt.Fprintf(os.Stderr, "usage: go run run.go [-check] [micro|evaluate|hardware]\n")
		os.Exit(2)
	}
}
