package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"time"
)

type MicroReport struct {
	Mode             string  `json:"mode"`
	HostOS           string  `json:"host_os"`
	HostArch         string  `json:"host_arch"`
	CatalogSyncOK    bool    `json:"catalog_sync_ok"`
	SwiftTestsRan    bool    `json:"swift_tests_ran"`
	SwiftTestsPassed bool    `json:"swift_tests_passed"`
	DurationMs       float64 `json:"duration_ms"`
	Note             string  `json:"note,omitempty"`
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

func runMicro(root string, check bool) int {
	start := time.Now()
	report := MicroReport{
		Mode:     "micro",
		HostOS:   runtime.GOOS,
		HostArch: runtime.GOARCH,
	}

	// 1. Always run deterministic lockstep catalog & license compliance check.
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

	// 2. Run DanteSynthesisKit Swift unit tests when on macOS with `swift` toolchain.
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
		if !report.CatalogSyncOK {
			return 1
		}
		if runtime.GOOS == "darwin" && !report.SwiftTestsPassed {
			return 1
		}
	}
	return 0
}

func runHardware(root string, check bool) int {
	if runtime.GOOS != "darwin" || runtime.GOARCH != "arm64" {
		fmt.Fprintf(os.Stderr, "hardware mode requires Apple Silicon macOS (got %s/%s); run micro mode on CI VMs.\n", runtime.GOOS, runtime.GOARCH)
		if check {
			return 2
		}
		return 0
	}
	fmt.Println("Hardware Kokoro Core ML benchmark harness: requires pre-installed offline pack under Application Support/Dante for Creators/SynthesisModels.")
	fmt.Println("Target thresholds: RTF < 1.0, cold TTFA < 1500 ms, warm TTFA < 350 ms, 100/100 crash-free soak.")
	if check {
		fmt.Fprintln(os.Stderr, "hardware -check requires physical-device Kokoro RTF/TTFA soak runner (Phase D #106); use micro -check on CI.")
		return 2
	}
	return runMicro(root, false)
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
	case "hardware":
		os.Exit(runHardware(root, *checkFlag))
	default:
		fmt.Fprintf(os.Stderr, "usage: go run run.go [-check] [micro|hardware]\n")
		os.Exit(2)
	}
}
