// SPDX-License-Identifier: Apache-2.0

package handoff

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/mux"
)

type forbiddenCreateStore struct{}

func (forbiddenCreateStore) Create(context.Context, *HandoffPack) error { return ErrForbidden }
func (forbiddenCreateStore) GetByTokenHash(context.Context, string) (*HandoffPack, error) {
	return nil, ErrNotFound
}
func (forbiddenCreateStore) Revoke(context.Context, string, string, time.Time) error {
	return ErrForbidden
}

func TestHandleCreateAndRevokeMapStoreErrForbiddenTo403(t *testing.T) {
	h := NewHandler(forbiddenCreateStore{}, R2Config{}, func(_ *http.Request) (Principal, error) {
		return Principal{UserID: "u-editor", WorkspaceID: "ws-1"}, nil
	})
	router := mux.NewRouter()
	h.RegisterRoutes(router)

	reqCreate := httptest.NewRequest(http.MethodPost, "/v1/handoff", strings.NewReader(`{
		"scriptId": "scr-1",
		"scriptTitle": "Test Script",
		"inlineFiles": [{"filename": "captions.srt", "content": "1\n00:00:00,000 --> 00:00:01,000\nHi\n"}]
	}`))
	recCreate := httptest.NewRecorder()
	router.ServeHTTP(recCreate, reqCreate)
	if recCreate.Code != http.StatusForbidden {
		t.Fatalf("expected 403 when store.Create returns ErrForbidden, got %d: %s", recCreate.Code, recCreate.Body.String())
	}

	reqRevoke := httptest.NewRequest(http.MethodDelete, "/v1/handoff/some-token", nil)
	recRevoke := httptest.NewRecorder()
	router.ServeHTTP(recRevoke, reqRevoke)
	if recRevoke.Code != http.StatusForbidden {
		t.Fatalf("expected 403 when store.Revoke returns ErrForbidden, got %d: %s", recRevoke.Code, recRevoke.Body.String())
	}
}
