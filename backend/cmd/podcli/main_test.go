// Copyright 2026 Playbook Interactive Media LLC (Dante for Creators).
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"bytes"
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"go.uber.org/zap/zaptest"

	dantegrpc "github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/api/grpc"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/version"
)

func executePodCLI(t *testing.T, stdin string, args ...string) (string, error) {
	t.Helper()
	cmd := newRootCmd()
	var stdout, stderr bytes.Buffer
	cmd.SetOut(&stdout)
	cmd.SetErr(&stderr)
	cmd.SetIn(strings.NewReader(stdin))
	cmd.SetArgs(args)
	err := cmd.Execute()
	return stdout.String(), err
}

func TestPodCLIVersion(t *testing.T) {
	t.Parallel()

	out, err := executePodCLI(t, "", "version")
	if err != nil {
		t.Fatalf("podcli version: %v", err)
	}
	if !strings.Contains(out, version.VERSION) || !strings.Contains(out, version.REVISION) {
		t.Fatalf("expected version %q and revision %q in output, got %q", version.VERSION, version.REVISION, out)
	}
}

func TestPodCLICheckHTTP(t *testing.T) {
	t.Parallel()

	mux := http.NewServeMux()
	mux.HandleFunc("/ok", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"status":"ok"}`))
	})
	mux.HandleFunc("/unhealthy", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusServiceUnavailable)
		_, _ = w.Write([]byte(`{"status":"unavailable"}`))
	})
	mux.HandleFunc("/no-content", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	})
	ts := httptest.NewServer(mux)
	defer ts.Close()

	// 200 OK passes.
	out, err := executePodCLI(t, "", "check", "http", ts.URL+"/ok", "--timeout", "2s")
	if err != nil {
		t.Fatalf("check http 200: %v (out=%q)", err, out)
	}
	if !strings.Contains(out, "HTTP 200") {
		t.Fatalf("expected HTTP 200 in output, got %q", out)
	}

	// 503 fails when expecting 200.
	out, err = executePodCLI(t, "", "check", "http", ts.URL+"/unhealthy", "--timeout", "2s")
	if err == nil {
		t.Fatalf("expected error for HTTP 503, got nil (out=%q)", out)
	}
	if !strings.Contains(out, "HTTP 503") {
		t.Fatalf("expected HTTP 503 in output, got %q", out)
	}

	// Custom expected-status passes.
	out, err = executePodCLI(t, "", "check", "http", ts.URL+"/no-content", "--expected-status", "204")
	if err != nil {
		t.Fatalf("check http 204: %v (out=%q)", err, out)
	}

	// Non-HTTP scheme is rejected.
	if _, err := executePodCLI(t, "", "check", "http", "file:///etc/passwd"); err == nil {
		t.Fatalf("expected error for non-http scheme")
	}
}

func TestPodCLICheckGRPC(t *testing.T) {
	t.Parallel()

	srv := dantegrpc.NewServer(dantegrpc.Config{
		Host:  "127.0.0.1",
		Port:  "0",
		PodID: "podcli-grpc-test",
	}, zaptest.NewLogger(t))
	if err := srv.ListenAndServe(); err != nil {
		t.Fatalf("ListenAndServe: %v", err)
	}
	defer func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = srv.Shutdown(ctx)
	}()

	// Overall health check SERVING passes.
	out, err := executePodCLI(t, "", "check", "grpc", srv.Addr(), "--timeout", "3s")
	if err != nil {
		t.Fatalf("check grpc SERVING: %v (out=%q)", err, out)
	}
	if !strings.Contains(out, "SERVING") {
		t.Fatalf("expected SERVING in output, got %q", out)
	}

	// Named service health check SERVING passes.
	out, err = executePodCLI(t, "", "check", "grpc", srv.Addr(), "--service", dantegrpc.StudioServiceName, "--timeout", "3s")
	if err != nil {
		t.Fatalf("check grpc StudioService SERVING: %v (out=%q)", err, out)
	}
	if !strings.Contains(out, "SERVING") {
		t.Fatalf("expected SERVING in output, got %q", out)
	}

	// NOT_SERVING fails with non-zero error.
	srv.SetServing(false)
	out, err = executePodCLI(t, "", "check", "grpc", srv.Addr(), "--timeout", "3s")
	if err == nil {
		t.Fatalf("expected error when gRPC server is NOT_SERVING, got nil (out=%q)", out)
	}
	if !strings.Contains(out, "NOT_SERVING") {
		t.Fatalf("expected NOT_SERVING in output, got %q", out)
	}
}

func TestPodCLIWebSocketEchoAndBearerAuth(t *testing.T) {
	t.Parallel()

	const expectedToken = "test-director-jwt-token-12345"

	var (
		mu           sync.Mutex
		capturedAuth string
		upgrader     = websocket.Upgrader{CheckOrigin: func(*http.Request) bool { return true }}
	)

	wsServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		authHdr := r.Header.Get("Authorization")
		mu.Lock()
		capturedAuth = authHdr
		mu.Unlock()

		if authHdr != "Bearer "+expectedToken {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}

		conn, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			return
		}
		defer func() { _ = conn.Close() }()

		for {
			mt, msg, err := conn.ReadMessage()
			if err != nil {
				return
			}
			if err := conn.WriteMessage(mt, append([]byte("echo:"), msg...)); err != nil {
				return
			}
		}
	}))
	defer wsServer.Close()

	wsURL := "ws" + strings.TrimPrefix(wsServer.URL, "http")

	// Missing token must fail handshake with HTTP 401.
	if _, err := executePodCLI(t, "", "ws", wsURL, "--message", "ping", "--timeout", "2s"); err == nil {
		t.Fatalf("expected error when Authorization Bearer token is omitted")
	}

	// Valid Bearer token echoes message cleanly.
	out, err := executePodCLI(t, "", "ws", wsURL, "--token", expectedToken, "--message", "director:cue:hello", "--timeout", "2s")
	if err != nil {
		t.Fatalf("podcli ws with token: %v (out=%q)", err, out)
	}
	if strings.TrimSpace(out) != "echo:director:cue:hello" {
		t.Fatalf("expected echoed message %q, got %q", "echo:director:cue:hello", out)
	}

	mu.Lock()
	gotAuth := capturedAuth
	mu.Unlock()
	if gotAuth != "Bearer "+expectedToken {
		t.Fatalf("expected Authorization header %q, got %q", "Bearer "+expectedToken, gotAuth)
	}

	// Streaming mode via stdin drains cleanly until EOF with zero races.
	streamOut, err := executePodCLI(t, "line-one\nline-two\n", "ws", wsURL, "--token", expectedToken, "--timeout", "2s")
	if err != nil {
		t.Fatalf("podcli ws stream mode: %v (out=%q)", err, streamOut)
	}
	if !strings.Contains(streamOut, "echo:line-one") || !strings.Contains(streamOut, "echo:line-two") {
		t.Fatalf("expected streamed echoes for line-one and line-two, got %q", streamOut)
	}
}

func TestPodCLIWebSocketEnvTokenFallbackAndCleanTimeout(t *testing.T) {
	const envToken = "env-director-jwt-token-98765"

	var (
		mu       sync.Mutex
		gotAuths []string
		upgrader = websocket.Upgrader{CheckOrigin: func(*http.Request) bool { return true }}
	)

	wsServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		authHdr := r.Header.Get("Authorization")
		mu.Lock()
		gotAuths = append(gotAuths, authHdr)
		mu.Unlock()

		if authHdr != "Bearer "+envToken {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}

		conn, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			return
		}
		defer func() { _ = conn.Close() }()

		if r.URL.Path == "/idle" {
			// Hold connection open until client closes or times out.
			for {
				if _, _, err := conn.ReadMessage(); err != nil {
					return
				}
			}
		}

		for {
			mt, msg, err := conn.ReadMessage()
			if err != nil {
				return
			}
			if err := conn.WriteMessage(mt, append([]byte("env-echo:"), msg...)); err != nil {
				return
			}
		}
	}))
	defer wsServer.Close()

	t.Setenv("DANTE_TOKEN", envToken)
	wsURL := "ws" + strings.TrimPrefix(wsServer.URL, "http")

	// Omitting --token falls back cleanly to DANTE_TOKEN environment variable.
	out, err := executePodCLI(t, "", "ws", wsURL, "--message", "hello-env", "--timeout", "2s")
	if err != nil {
		t.Fatalf("podcli ws with DANTE_TOKEN env fallback: %v (out=%q)", err, out)
	}
	if strings.TrimSpace(out) != "env-echo:hello-env" {
		t.Fatalf("expected %q, got %q", "env-echo:hello-env", out)
	}

	// Streaming mode over an idle WebSocket with open stdin exits cleanly (err == nil) on session timeout.
	pr, pw := io.Pipe()
	t.Cleanup(func() {
		_ = pw.Close()
		_ = pr.Close()
	})
	cmd := newRootCmd()
	var stdout, stderr bytes.Buffer
	cmd.SetOut(&stdout)
	cmd.SetErr(&stderr)
	cmd.SetIn(pr)
	cmd.SetArgs([]string{"ws", wsURL + "/idle", "--timeout", "150ms"})
	if err := cmd.Execute(); err != nil {
		t.Fatalf("expected clean exit on intentional websocket session timeout, got %v (stderr=%q)", err, stderr.String())
	}
}

func TestPodCLIWebSocketCleartextTokenGuard(t *testing.T) {
	// Non-loopback cleartext ws:// with --token MUST be refused unless --allow-insecure-ws-token is set.
	_, err := executePodCLI(t, "", "ws", "ws://remote.example.com:9898/v1/director/rooms/r1/ws", "--token", "secret-jwt", "--timeout", "100ms")
	if err == nil || !strings.Contains(err.Error(), "allow-insecure-ws-token") {
		t.Fatalf("expected cleartext non-loopback ws:// token refusal, got %v", err)
	}

	// Same check for DANTE_TOKEN env fallback.
	t.Setenv("DANTE_TOKEN", "secret-env-jwt")
	_, err = executePodCLI(t, "", "ws", "ws://198.51.100.10:9898/ws", "--timeout", "100ms")
	if err == nil || !strings.Contains(err.Error(), "allow-insecure-ws-token") {
		t.Fatalf("expected cleartext non-loopback ws:// env token refusal, got %v", err)
	}

	// Passing --allow-insecure-ws-token bypasses the guard and attempts the dial.
	_, err = executePodCLI(t, "", "ws", "ws://198.51.100.10:1/ws", "--allow-insecure-ws-token", "--timeout", "100ms")
	if err == nil || strings.Contains(err.Error(), "refusing to send Authorization") {
		t.Fatalf("expected --allow-insecure-ws-token to pass guard and fail on dial, got %v", err)
	}
}
