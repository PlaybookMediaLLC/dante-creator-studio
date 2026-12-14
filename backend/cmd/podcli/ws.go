// Copyright 2018 Stefan Prodan (podinfo SRE foundation).
// Copyright 2026 Playbook Interactive Media LLC (Dante for Creators).
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"bufio"
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"
	"github.com/spf13/cobra"
)

const maxWSReadBytes = 1 << 20 // 1 MiB cap against OOM

func newWSCmd() *cobra.Command {
	var (
		message              string
		token                string
		timeout              time.Duration
		allowInsecureWSToken bool
	)

	cmd := &cobra.Command{
		Use:   "ws <ws-url>",
		Short: "Connect to a WebSocket endpoint (including Dante Remote Director Console)",
		Args:  cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			return runWS(cmd, args[0], message, token, timeout, allowInsecureWSToken)
		},
	}

	cmd.Flags().StringVar(&message, "message", "", "Single text message to send and await one response")
	cmd.Flags().StringVar(&token, "token", "", "Optional Bearer JWT token sent via Authorization header (falls back to DANTE_TOKEN env var)")
	cmd.Flags().DurationVar(&timeout, "timeout", defaultProbeTimeout, "Connection and read/write timeout")
	cmd.Flags().BoolVar(&allowInsecureWSToken, "allow-insecure-ws-token", false, "Allow sending Authorization Bearer token over non-loopback cleartext ws:// URLs")
	return cmd
}

func runWS(cmd *cobra.Command, rawURL, message, token string, timeout time.Duration, allowInsecureWSToken bool) error {
	if timeout <= 0 {
		timeout = defaultProbeTimeout
	}
	parsed, err := url.Parse(strings.TrimSpace(rawURL))
	if err != nil || parsed.Host == "" || (parsed.Scheme != "ws" && parsed.Scheme != "wss") {
		return fmt.Errorf("invalid websocket url %q: scheme must be ws or wss with non-empty host", rawURL)
	}

	headers := http.Header{}
	headers.Set("User-Agent", "podcli-dante")
	tok := strings.TrimSpace(token)
	if tok == "" {
		tok = strings.TrimSpace(os.Getenv("DANTE_TOKEN"))
	}
	if tok != "" {
		if strings.EqualFold(parsed.Scheme, "ws") && !isLoopbackHost(parsed.Hostname()) && !allowInsecureWSToken {
			return fmt.Errorf("refusing to send Authorization token over cleartext non-loopback ws:// URL %q (use wss:// or pass --allow-insecure-ws-token)", parsed.Host)
		}
		headers.Set("Authorization", "Bearer "+tok)
	}

	baseCtx := cmd.Context()
	if baseCtx == nil {
		baseCtx = context.Background()
	}
	ctx, cancel := context.WithTimeout(baseCtx, timeout)
	defer cancel()

	dialer := websocket.Dialer{
		HandshakeTimeout: timeout,
		TLSClientConfig: &tls.Config{
			MinVersion: tls.VersionTLS12,
		},
	}
	conn, resp, err := dialer.DialContext(ctx, parsed.String(), headers)
	if resp != nil && resp.Body != nil {
		defer func() { _ = resp.Body.Close() }()
	}
	if err != nil {
		if resp != nil {
			return fmt.Errorf("websocket dial failed (HTTP %d): %w", resp.StatusCode, err)
		}
		return fmt.Errorf("websocket dial failed: %w", err)
	}
	defer func() { _ = conn.Close() }()
	conn.SetReadLimit(maxWSReadBytes)

	deadline := time.Now().Add(timeout)
	_ = conn.SetReadDeadline(deadline)
	_ = conn.SetWriteDeadline(deadline)

	if message != "" {
		if err := conn.WriteMessage(websocket.TextMessage, []byte(message)); err != nil {
			return fmt.Errorf("websocket write failed: %w", err)
		}
		_, payload, err := conn.ReadMessage()
		if err != nil {
			return fmt.Errorf("websocket read failed: %w", err)
		}
		_, _ = fmt.Fprintf(cmd.OutOrStdout(), "%s\n", string(payload))
		_ = conn.WriteControl(
			websocket.CloseMessage,
			websocket.FormatCloseMessage(websocket.CloseNormalClosure, ""),
			time.Now().Add(time.Second),
		)
		return nil
	}

	return streamWS(ctx, cmd, conn)
}

func streamWS(ctx context.Context, cmd *cobra.Command, conn *websocket.Conn) error {
	var writeMu sync.Mutex
	readDone := make(chan error, 1)

	go func() {
		for {
			_, payload, err := conn.ReadMessage()
			if err != nil {
				readDone <- err
				return
			}
			_, _ = fmt.Fprintf(cmd.OutOrStdout(), "%s\n", string(payload))
		}
	}()

	stdinDone := make(chan error, 1)
	go func() {
		scanner := bufio.NewScanner(cmd.InOrStdin())
		for scanner.Scan() {
			line := scanner.Bytes()
			writeMu.Lock()
			err := conn.WriteMessage(websocket.TextMessage, line)
			writeMu.Unlock()
			if err != nil {
				stdinDone <- err
				return
			}
		}
		stdinDone <- scanner.Err()
	}()

	select {
	case <-ctx.Done():
		writeMu.Lock()
		_ = conn.WriteControl(
			websocket.CloseMessage,
			websocket.FormatCloseMessage(websocket.CloseNormalClosure, ""),
			time.Now().Add(time.Second),
		)
		writeMu.Unlock()
		_ = conn.SetReadDeadline(time.Now())
		_ = conn.Close()
		<-readDone
		return nil
	case err := <-readDone:
		if err != nil &&
			!websocket.IsCloseError(err, websocket.CloseNormalClosure, websocket.CloseGoingAway) &&
			!errors.Is(err, context.DeadlineExceeded) &&
			!errors.Is(err, os.ErrDeadlineExceeded) &&
			!isNetTimeout(err) {
			return fmt.Errorf("websocket read closed: %w", err)
		}
		return nil
	case err := <-stdinDone:
		writeMu.Lock()
		_ = conn.WriteControl(
			websocket.CloseMessage,
			websocket.FormatCloseMessage(websocket.CloseNormalClosure, ""),
			time.Now().Add(time.Second),
		)
		writeMu.Unlock()
		// Allow brief drain for any final echoed response before closing reader.
		_ = conn.SetReadDeadline(time.Now().Add(100 * time.Millisecond))
		<-readDone
		if err != nil {
			return fmt.Errorf("stdin read failed: %w", err)
		}
		return nil
	}
}

func isLoopbackHost(host string) bool {
	h := strings.TrimSpace(strings.Trim(host, "[]"))
	if strings.EqualFold(h, "localhost") {
		return true
	}
	ip := net.ParseIP(h)
	return ip != nil && ip.IsLoopback()
}

func isNetTimeout(err error) bool {
	var netErr net.Error
	return errors.As(err, &netErr) && netErr.Timeout()
}
