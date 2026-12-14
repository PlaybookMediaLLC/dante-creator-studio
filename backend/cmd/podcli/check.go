// Copyright 2018 Stefan Prodan (podinfo SRE foundation).
// Copyright 2026 Playbook Interactive Media LLC (Dante for Creators).
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/spf13/cobra"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/credentials/insecure"
	healthpb "google.golang.org/grpc/health/grpc_health_v1"
)

const (
	defaultProbeTimeout = 5 * time.Second
	maxHTTPRedirects    = 5
)

func newCheckCmd() *cobra.Command {
	checkCmd := &cobra.Command{
		Use:   "check",
		Short: "Run readiness/liveness probes against HTTP or gRPC endpoints",
	}

	checkCmd.AddCommand(
		newCheckHTTPCmd(),
		newCheckGRPCCmd(),
	)

	return checkCmd
}

func newCheckHTTPCmd() *cobra.Command {
	var (
		timeout        time.Duration
		expectedStatus int
	)

	cmd := &cobra.Command{
		Use:   "http <url>",
		Short: "Check an HTTP(S) endpoint status code and latency",
		Args:  cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			return runCheckHTTP(cmd, args[0], timeout, expectedStatus)
		},
	}

	cmd.Flags().DurationVar(&timeout, "timeout", defaultProbeTimeout, "HTTP request timeout")
	cmd.Flags().IntVar(&expectedStatus, "expected-status", http.StatusOK, "Expected HTTP status code")
	return cmd
}

func runCheckHTTP(cmd *cobra.Command, rawURL string, timeout time.Duration, expectedStatus int) error {
	if timeout <= 0 {
		timeout = defaultProbeTimeout
	}
	parsed, err := url.Parse(strings.TrimSpace(rawURL))
	if err != nil || parsed.Host == "" || (parsed.Scheme != "http" && parsed.Scheme != "https") {
		return fmt.Errorf("invalid http url %q: scheme must be http or https with non-empty host", rawURL)
	}

	baseCtx := cmd.Context()
	if baseCtx == nil {
		baseCtx = context.Background()
	}
	ctx, cancel := context.WithTimeout(baseCtx, timeout)
	defer cancel()

	client := &http.Client{
		Timeout: timeout,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) >= maxHTTPRedirects {
				return errors.New("stopped after too many redirects")
			}
			if req.URL.Scheme != "http" && req.URL.Scheme != "https" {
				return fmt.Errorf("disallowed redirect scheme %q", req.URL.Scheme)
			}
			return nil
		},
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, parsed.String(), http.NoBody)
	if err != nil {
		return fmt.Errorf("build http request: %w", err)
	}
	req.Header.Set("User-Agent", "podcli-dante")

	start := time.Now()
	resp, err := client.Do(req)
	if err != nil {
		return fmt.Errorf("http probe failed: %w", err)
	}
	defer func() { _ = resp.Body.Close() }()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
	latency := time.Since(start)

	_, _ = fmt.Fprintf(cmd.OutOrStdout(), "HTTP %d (%s) in %s\n", resp.StatusCode, http.StatusText(resp.StatusCode), latency.Round(time.Millisecond))
	if resp.StatusCode != expectedStatus {
		return fmt.Errorf("unexpected HTTP status %d (expected %d)", resp.StatusCode, expectedStatus)
	}
	return nil
}

func newCheckGRPCCmd() *cobra.Command {
	var (
		service string
		timeout time.Duration
		useTLS  bool
	)

	cmd := &cobra.Command{
		Use:   "grpc <addr>",
		Short: "Check a gRPC endpoint using standard grpc.health.v1.Health/Check",
		Args:  cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			return runCheckGRPC(cmd, args[0], service, timeout, useTLS)
		},
	}

	cmd.Flags().StringVar(&service, "service", "", "gRPC service name to probe (empty checks overall server health)")
	cmd.Flags().DurationVar(&timeout, "timeout", defaultProbeTimeout, "gRPC health check timeout")
	cmd.Flags().BoolVar(&useTLS, "tls", false, "Use TLS transport credentials")
	return cmd
}

func runCheckGRPC(cmd *cobra.Command, addr, service string, timeout time.Duration, useTLS bool) error {
	target := strings.TrimSpace(addr)
	if target == "" {
		return errors.New("grpc target address is required")
	}
	if timeout <= 0 {
		timeout = defaultProbeTimeout
	}

	creds := insecure.NewCredentials()
	if useTLS {
		creds = credentials.NewTLS(&tls.Config{MinVersion: tls.VersionTLS12})
	}

	conn, err := grpc.NewClient(target, grpc.WithTransportCredentials(creds))
	if err != nil {
		return fmt.Errorf("dial grpc target %q: %w", target, err)
	}
	defer func() { _ = conn.Close() }()

	baseCtx := cmd.Context()
	if baseCtx == nil {
		baseCtx = context.Background()
	}
	ctx, cancel := context.WithTimeout(baseCtx, timeout)
	defer cancel()

	start := time.Now()
	resp, err := healthpb.NewHealthClient(conn).Check(ctx, &healthpb.HealthCheckRequest{
		Service: service,
	})
	if err != nil {
		return fmt.Errorf("grpc health check failed: %w", err)
	}
	latency := time.Since(start)

	statusStr := resp.GetStatus().String()
	_, _ = fmt.Fprintf(cmd.OutOrStdout(), "gRPC health status=%s service=%q in %s\n", statusStr, service, latency.Round(time.Millisecond))
	if resp.GetStatus() != healthpb.HealthCheckResponse_SERVING {
		return fmt.Errorf("grpc service %q is not serving: %s", service, statusStr)
	}
	return nil
}
