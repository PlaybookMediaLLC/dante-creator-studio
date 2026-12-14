// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package http

import (
	"bytes"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestMaxBodyBytesMiddlewareAllowsHandoffUpTo3MiB(t *testing.T) {
	mw := MaxBodyBytesMiddleware()(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if _, err := io.ReadAll(r.Body); err != nil {
			w.WriteHeader(http.StatusRequestEntityTooLarge)
			return
		}
		w.WriteHeader(http.StatusOK)
	}))

	// 2 MiB inline handoff pack passes the outer middleware (previously rejected at 1 MiB).
	payload2MiB := bytes.Repeat([]byte("a"), 2<<20)
	reqOK := httptest.NewRequest(http.MethodPost, "/v1/handoff", bytes.NewReader(payload2MiB))
	recOK := httptest.NewRecorder()
	mw.ServeHTTP(recOK, reqOK)
	if recOK.Code != http.StatusOK {
		t.Fatalf("expected 200 for 2 MiB /v1/handoff payload, got %d", recOK.Code)
	}

	// >3 MiB payload on /v1/handoff is still rejected with 413.
	payloadOver3MiB := bytes.Repeat([]byte("b"), (3<<20)+1)
	reqTooLarge := httptest.NewRequest(http.MethodPost, "/v1/handoff", bytes.NewReader(payloadOver3MiB))
	recTooLarge := httptest.NewRecorder()
	mw.ServeHTTP(recTooLarge, reqTooLarge)
	if recTooLarge.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("expected 413 for >3 MiB /v1/handoff payload, got %d", recTooLarge.Code)
	}
}
