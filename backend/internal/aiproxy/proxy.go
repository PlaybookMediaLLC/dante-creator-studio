// SPDX-License-Identifier: Apache-2.0

package aiproxy

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/gorilla/mux"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/security"
)

const (
	// DefaultGeminiBaseURL is the pinned upstream Gemini API origin.
	DefaultGeminiBaseURL = "https://generativelanguage.googleapis.com"
	// MaxGenerateBodyBytes caps text generation requests at 2 MiB.
	MaxGenerateBodyBytes int64 = 2 * 1024 * 1024
	// MaxImageBodyBytes caps image generation requests at 16 MiB.
	MaxImageBodyBytes int64 = 16 * 1024 * 1024
	// MaxGenerateResponseBytes caps text generation responses at 4 MiB.
	MaxGenerateResponseBytes int64 = 4 * 1024 * 1024
	// MaxImageResponseBytes caps image generation responses at 32 MiB.
	MaxImageResponseBytes int64 = 32 * 1024 * 1024
	// DefaultGenerateTimeout is the upstream timeout for text generation.
	DefaultGenerateTimeout = 45 * time.Second
	// DefaultImageTimeout is the upstream timeout for image generation.
	DefaultImageTimeout = 90 * time.Second
)

// ErrRedirectsDisabled is returned by CheckRedirect to enforce zero redirect following.
var ErrRedirectsDisabled = errors.New("upstream redirects are disabled")

// ErrForbidden indicates an authenticated caller was blocked by organization policy (e.g. MFA/SSO/membership).
var ErrForbidden = errors.New("forbidden")

var (
	// AllowedTextModels is the strict allowlist of permitted Gemini text models.
	AllowedTextModels = map[string]struct{}{
		"gemini-4-hydrogen":     {},
		"gemini-3.5-flash-lite": {},
		"gemini-4-neon":         {},
		"gemini-4-carbon":       {},
	}

	// AllowedImageModels is the strict allowlist of permitted Gemini image models.
	AllowedImageModels = map[string]struct{}{
		"gemini-nano-banana-2.1":      {},
		"gemini-3.1-flash-lite-image": {},
		"gemini-3-pro-image":          {},
	}

	// StudioOnlyModels require a studio or enterprise tier plan.
	StudioOnlyModels = map[string]struct{}{
		"gemini-3-pro-image": {},
		"gemini-4-carbon":    {},
	}

	// AllowedGeminiRequestKeys is the strict top-level Gemini request JSON key allowlist.
	AllowedGeminiRequestKeys = map[string]struct{}{
		"systemInstruction": {},
		"contents":          {},
		"generationConfig":  {},
		"tools":             {},
		"safetySettings":    {},
	}
)

// IsModelAllowedForTier reports whether tier may invoke model.
func IsModelAllowedForTier(model string, tier PlanTier) bool {
	if _, studioOnly := StudioOnlyModels[model]; studioOnly {
		norm := NormalizePlanTier(tier)
		return norm == TierStudio || norm == TierEnterprise
	}
	return true
}

// PrincipalInfo carries lightweight authenticated tenant context without coupling aiproxy to internal/auth.
type PrincipalInfo struct {
	UserID        string
	OrgID         string
	Tier          PlanTier
	AllowHostedAI bool
	LimitOverride map[QuotaKind]int
}

// PrincipalExtractor resolves PrincipalInfo from an incoming HTTP request.
type PrincipalExtractor func(*http.Request) (PrincipalInfo, bool)

// PrincipalErrorExtractor resolves PrincipalInfo from an incoming HTTP request while
// preserving typed authorization/policy errors (e.g. ErrForbidden for 403 responses).
type PrincipalErrorExtractor func(*http.Request) (PrincipalInfo, error)

// Config configures the hardened streaming Gemini proxy Handler.
type Config struct {
	GeminiAPIKey             string
	UpstreamBaseURL          string
	QuotaStore               QuotaStore
	ExtractPrincipal         PrincipalExtractor
	ExtractPrincipalWithErr  PrincipalErrorExtractor
	HTTPTransport            http.RoundTripper
	GenerateTimeout          time.Duration
	ImageTimeout             time.Duration
	MaxGenerateBodyBytes     int64
	MaxImageBodyBytes        int64
	MaxGenerateResponseBytes int64
	MaxImageResponseBytes    int64
	Now                      func() time.Time
}

// Handler serves hardened, ACID-metered Gemini proxy endpoints with Anti-"AI Casino" settlement.
type Handler struct {
	apiKey          string
	upstreamBaseURL string
	store           QuotaStore
	extract         PrincipalExtractor
	extractWithErr  PrincipalErrorExtractor
	httpClient      *http.Client
	genTimeout      time.Duration
	imgTimeout      time.Duration
	maxGenReqBytes  int64
	maxImgReqBytes  int64
	maxGenRespBytes int64
	maxImgRespBytes int64
	nowFn           func() time.Time
}

// NewHandler constructs a hardened Gemini proxy Handler with redirects strictly disabled.
func NewHandler(cfg Config) *Handler {
	baseURL := strings.TrimRight(strings.TrimSpace(cfg.UpstreamBaseURL), "/")
	if baseURL == "" {
		baseURL = DefaultGeminiBaseURL
	}
	genTimeout := cfg.GenerateTimeout
	if genTimeout <= 0 {
		genTimeout = DefaultGenerateTimeout
	}
	imgTimeout := cfg.ImageTimeout
	if imgTimeout <= 0 {
		imgTimeout = DefaultImageTimeout
	}
	maxGenReq := cfg.MaxGenerateBodyBytes
	if maxGenReq <= 0 {
		maxGenReq = MaxGenerateBodyBytes
	}
	maxImgReq := cfg.MaxImageBodyBytes
	if maxImgReq <= 0 {
		maxImgReq = MaxImageBodyBytes
	}
	maxGenResp := cfg.MaxGenerateResponseBytes
	if maxGenResp <= 0 {
		maxGenResp = MaxGenerateResponseBytes
	}
	maxImgResp := cfg.MaxImageResponseBytes
	if maxImgResp <= 0 {
		maxImgResp = MaxImageResponseBytes
	}
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = func() time.Time { return time.Now().UTC() }
	}

	client := &http.Client{
		Transport: cfg.HTTPTransport,
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error {
			return ErrRedirectsDisabled
		},
	}

	return &Handler{
		apiKey:          strings.TrimSpace(cfg.GeminiAPIKey),
		upstreamBaseURL: baseURL,
		store:           cfg.QuotaStore,
		extract:         cfg.ExtractPrincipal,
		extractWithErr:  cfg.ExtractPrincipalWithErr,
		httpClient:      client,
		genTimeout:      genTimeout,
		imgTimeout:      imgTimeout,
		maxGenReqBytes:  maxGenReq,
		maxImgReqBytes:  maxImgReq,
		maxGenRespBytes: maxGenResp,
		maxImgRespBytes: maxImgResp,
		nowFn:           nowFn,
	}
}

// RegisterRoutes mounts the AI proxy endpoints on r.
func (h *Handler) RegisterRoutes(r *mux.Router) {
	r.HandleFunc("/v1/ai/status", h.HandleStatus).Methods(http.MethodGet)
	r.HandleFunc("/v1/ai/generate", h.HandleGenerate).Methods(http.MethodPost)
	r.HandleFunc("/v1/ai/image", h.HandleImage).Methods(http.MethodPost)
}

// HandleStatus reports proxy readiness and current monthly quota usage for the authenticated organization.
func (h *Handler) HandleStatus(w http.ResponseWriter, r *http.Request) {
	principal, ok := h.authenticate(w, r)
	if !ok {
		return
	}
	if h.apiKey == "" || h.store == nil {
		writeProxyError(w, http.StatusServiceUnavailable, "Hosted Gemini proxy is not configured on this deployment.", nil)
		return
	}
	if !principal.AllowHostedAI {
		writeProxyError(w, http.StatusForbidden, "Hosted AI is disabled by this organization's Enterprise NDA policy.", map[string]string{
			"X-Dante-Quota-Charged": "0",
		})
		return
	}

	period := CurrentBillingPeriod(h.nowFn())
	genUsed, err := h.store.SumActiveUnits(r.Context(), principal.OrgID, period, KindGenerate)
	if err != nil {
		writeProxyError(w, http.StatusInternalServerError, "Failed to query text quota usage.", nil)
		return
	}
	imgUsed, err := h.store.SumActiveUnits(r.Context(), principal.OrgID, period, KindImage)
	if err != nil {
		writeProxyError(w, http.StatusInternalServerError, "Failed to query image quota usage.", nil)
		return
	}
	genLimit := limitForPrincipal(principal, KindGenerate)
	imgLimit := limitForPrincipal(principal, KindImage)

	writeProxyJSON(w, http.StatusOK, map[string]any{
		"ok":     true,
		"status": "ready",
		"quota": map[string]any{
			"billingPeriod": period,
			"tier":          principal.Tier,
			"generate": map[string]int{
				"used":      genUsed,
				"limit":     genLimit,
				"remaining": max(0, genLimit-genUsed),
			},
			"image": map[string]int{
				"used":      imgUsed,
				"limit":     imgLimit,
				"remaining": max(0, imgLimit-imgUsed),
			},
		},
	}, nil)
}

// HandleGenerate forwards a text generation request with ACID quota reservation and 0-charge error settlement.
func (h *Handler) HandleGenerate(w http.ResponseWriter, r *http.Request) {
	h.handleForward(w, r, KindGenerate)
}

// HandleImage forwards an image generation request with ACID quota reservation and raw base64 passthrough.
func (h *Handler) HandleImage(w http.ResponseWriter, r *http.Request) {
	h.handleForward(w, r, KindImage)
}

type proxyEnvelope struct {
	Model   string                     `json:"model"`
	Task    string                     `json:"task,omitempty"`
	Request map[string]json.RawMessage `json:"request"`
}

func (h *Handler) handleForward(w http.ResponseWriter, r *http.Request, kind QuotaKind) {
	principal, ok := h.authenticate(w, r)
	if !ok {
		return
	}

	// Enterprise NDA check: fail closed with 403 and 0 units charged before any quota mutation or network call.
	if !principal.AllowHostedAI {
		writeProxyError(w, http.StatusForbidden, "Hosted AI is disabled by this organization's Enterprise NDA policy.", map[string]string{
			"X-Dante-Quota-Charged": "0",
		})
		return
	}

	if h.apiKey == "" || h.store == nil {
		writeProxyError(w, http.StatusServiceUnavailable, "Hosted Gemini proxy is not configured on this deployment.", map[string]string{
			"X-Dante-Quota-Charged": "0",
		})
		return
	}

	maxReqBytes := h.maxGenReqBytes
	maxRespBytes := h.maxGenRespBytes
	timeout := h.genTimeout
	modelAllowlist := AllowedTextModels
	if kind == KindImage {
		maxReqBytes = h.maxImgReqBytes
		maxRespBytes = h.maxImgRespBytes
		timeout = h.imgTimeout
		modelAllowlist = AllowedImageModels
	}

	if r.ContentLength > maxReqBytes {
		writeProxyError(w, http.StatusRequestEntityTooLarge, "Request payload exceeds proxy size limit.", map[string]string{
			"X-Dante-Quota-Charged": "0",
		})
		return
	}
	if r.Body == nil {
		writeProxyError(w, http.StatusBadRequest, "Request body is required.", nil)
		return
	}

	rawReqBytes, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxReqBytes))
	if err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			writeProxyError(w, http.StatusRequestEntityTooLarge, "Request payload exceeds proxy size limit.", map[string]string{
				"X-Dante-Quota-Charged": "0",
			})
			return
		}
		writeProxyError(w, http.StatusBadRequest, "Could not read request body.", nil)
		return
	}

	var envelope proxyEnvelope
	if err := json.Unmarshal(rawReqBytes, &envelope); err != nil {
		writeProxyError(w, http.StatusBadRequest, "Request body must be valid JSON.", nil)
		return
	}

	model := strings.TrimSpace(envelope.Model)
	if _, permitted := modelAllowlist[model]; !permitted {
		writeProxyError(w, http.StatusBadRequest, fmt.Sprintf("Requested model is not permitted for /%s.", kind), nil)
		return
	}

	if !IsModelAllowedForTier(model, principal.Tier) {
		writeProxyError(w, http.StatusForbidden, "Requested Studio model requires a Studio or Enterprise plan.", map[string]string{
			"X-Dante-Quota-Charged": "0",
		})
		return
	}

	if len(envelope.Request) == 0 {
		writeProxyError(w, http.StatusBadRequest, "Missing Gemini request payload object.", nil)
		return
	}

	for key := range envelope.Request {
		if _, allowed := AllowedGeminiRequestKeys[key]; !allowed {
			writeProxyError(w, http.StatusBadRequest, "Gemini request payload contains an unsupported top-level field.", nil)
			return
		}
	}

	canonicalReqBytes, err := marshalCanonicalRequest(envelope.Request)
	if err != nil {
		writeProxyError(w, http.StatusBadRequest, "Invalid Gemini request payload.", nil)
		return
	}

	now := h.nowFn().UTC()
	billingPeriod := CurrentBillingPeriod(now)
	rawIdemKey := r.Header.Get("X-Idempotency-Key")
	var idempotencyKey string
	if rawIdemKey != "" {
		sanitized, validKey := SanitizeIdempotencyKey(rawIdemKey)
		if !validKey {
			writeProxyError(w, http.StatusBadRequest, "Invalid X-Idempotency-Key header (must be 8-128 safe ASCII characters).", map[string]string{
				"X-Dante-Quota-Charged": "0",
			})
			return
		}
		idempotencyKey = sanitized
	} else {
		idempotencyKey = principal.OrgID + ":" + uuid.NewString()
	}

	limitUnits := limitForPrincipal(principal, kind)
	reqHash := HashRequestPayload(model, canonicalReqBytes)
	reservation, err := h.store.ReserveUnit(r.Context(), UsageLedgerEntry{
		OrgID:          principal.OrgID,
		Kind:           kind,
		IdempotencyKey: idempotencyKey,
		UserID:         principal.UserID,
		ModelID:        model,
		RequestHash:    reqHash,
		BillingPeriod:  billingPeriod,
		CreatedAt:      now,
	}, limitUnits)
	if err != nil {
		writeProxyError(w, http.StatusServiceUnavailable, "Failed to reserve AI quota unit.", map[string]string{
			"X-Dante-Quota-Charged": "0",
		})
		return
	}

	switch reservation.Status {
	case ReservationDuplicateConflict:
		writeProxyError(w, http.StatusConflict, "A request with this X-Idempotency-Key is already in progress or settled.", map[string]string{
			"X-Dante-Quota-Charged": "0",
		})
		return
	case ReservationQuotaExceeded:
		writeProxyError(w, http.StatusTooManyRequests, fmt.Sprintf("Monthly %s quota reached (%d/%d).", kind, reservation.UsedUnits, reservation.LimitUnits), map[string]string{
			"X-Dante-Quota-Charged":   "0",
			"X-Dante-Quota-Remaining": "0",
			"X-Dante-Quota-Limit":     strconv.Itoa(reservation.LimitUnits),
		})
		return
	case ReservationReserved:
		// Proceed to upstream Gemini call.
	}

	settle := func(state UsageState, units, httpStatus int) {
		h.settleReservationWithRetry(r.Context(), principal.OrgID, kind, idempotencyKey, SettleOutcome{
			State:             state,
			UnitsCharged:      units,
			HTTPStatus:        httpStatus,
			ExpectedCreatedAt: reservation.ReservedAt,
		})
	}

	upstreamURL := fmt.Sprintf("%s/v1beta/models/%s:generateContent", h.upstreamBaseURL, url.PathEscape(model))
	reqCtx, cancel := context.WithTimeout(r.Context(), timeout)
	defer cancel()

	upstreamReq, err := http.NewRequestWithContext(reqCtx, http.MethodPost, upstreamURL, bytes.NewReader(canonicalReqBytes))
	if err != nil {
		settle(StateReleased, 0, http.StatusBadGateway)
		writeProxyError(w, http.StatusBadGateway, "Could not construct upstream Gemini request.", map[string]string{
			"X-Dante-Quota-Charged": "0",
		})
		return
	}
	upstreamReq.Header.Set("Content-Type", "application/json")
	upstreamReq.Header.Set("Accept", "application/json")
	upstreamReq.Header.Set("x-goog-api-key", h.apiKey)

	resp, err := h.httpClient.Do(upstreamReq)
	if err != nil {
		status := http.StatusBadGateway
		msg := "Upstream Gemini service is temporarily unavailable."
		if errors.Is(err, context.DeadlineExceeded) {
			status = http.StatusGatewayTimeout
			msg = "Upstream Gemini request timed out."
		}
		settle(StateReleased, 0, status)
		writeProxyError(w, status, msg, map[string]string{
			"X-Dante-Quota-Charged":   "0",
			"X-Dante-Quota-Remaining": strconv.Itoa(min(reservation.LimitUnits, reservation.RemainingUnits+1)),
			"X-Dante-Quota-Limit":     strconv.Itoa(reservation.LimitUnits),
		})
		return
	}
	defer resp.Body.Close()

	upstreamBytes, err := io.ReadAll(io.LimitReader(resp.Body, maxRespBytes+1))
	if err != nil {
		status := http.StatusBadGateway
		msg := "Failed to read upstream Gemini response."
		if errors.Is(err, context.DeadlineExceeded) {
			status = http.StatusGatewayTimeout
			msg = "Upstream Gemini request timed out."
		}
		settle(StateReleased, 0, status)
		writeProxyError(w, status, msg, map[string]string{
			"X-Dante-Quota-Charged":   "0",
			"X-Dante-Quota-Remaining": strconv.Itoa(min(reservation.LimitUnits, reservation.RemainingUnits+1)),
			"X-Dante-Quota-Limit":     strconv.Itoa(reservation.LimitUnits),
		})
		return
	}
	if int64(len(upstreamBytes)) > maxRespBytes {
		settle(StateReleased, 0, http.StatusBadGateway)
		writeProxyError(w, http.StatusBadGateway, "Upstream Gemini response exceeded proxy size limit.", map[string]string{
			"X-Dante-Quota-Charged":   "0",
			"X-Dante-Quota-Remaining": strconv.Itoa(min(reservation.LimitUnits, reservation.RemainingUnits+1)),
			"X-Dante-Quota-Limit":     strconv.Itoa(reservation.LimitUnits),
		})
		return
	}

	setProxySecurityHeaders(w)
	if resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode == http.StatusServiceUnavailable {
		if retryAfter := sanitizeRetryAfter(resp.Header.Get("Retry-After")); retryAfter != "" {
			w.Header().Set("Retry-After", retryAfter)
		}
	}

	// Anti-"AI Casino" settlement for 2xx responses: charge 1 ONLY for usable non-blocked output,
	// and pass raw response bytes completely untouched to preserve base64 image integrity.
	if resp.StatusCode >= 200 && resp.StatusCode < 300 {
		usable := HasUsableGeminiCandidate(upstreamBytes)
		if usable {
			settle(StateCommitted, 1, resp.StatusCode)
			w.Header().Set("X-Dante-Quota-Charged", "1")
			w.Header().Set("X-Dante-Quota-Remaining", strconv.Itoa(reservation.RemainingUnits))
		} else {
			settle(StateReleased, 0, resp.StatusCode)
			w.Header().Set("X-Dante-Quota-Charged", "0")
			w.Header().Set("X-Dante-Quota-Remaining", strconv.Itoa(min(reservation.LimitUnits, reservation.RemainingUnits+1)))
		}
		w.Header().Set("X-Dante-Quota-Limit", strconv.Itoa(reservation.LimitUnits))
		w.WriteHeader(resp.StatusCode)
		_, _ = w.Write(upstreamBytes)
		return
	}

	// Upstream 4xx/5xx: always settle at 0 units charged and redact secrets from error body.
	settle(StateReleased, 0, resp.StatusCode)
	w.Header().Set("X-Dante-Quota-Charged", "0")
	w.Header().Set("X-Dante-Quota-Remaining", strconv.Itoa(min(reservation.LimitUnits, reservation.RemainingUnits+1)))
	w.Header().Set("X-Dante-Quota-Limit", strconv.Itoa(reservation.LimitUnits))
	w.WriteHeader(resp.StatusCode)
	safeBody := RedactSecrets(string(upstreamBytes), h.apiKey, r.Header.Get("Authorization"))
	_, _ = io.WriteString(w, safeBody)
}

func (h *Handler) settleReservationWithRetry(
	reqCtx context.Context,
	orgID string,
	kind QuotaKind,
	idempotencyKey string,
	outcome SettleOutcome,
) {
	settleCtx, cancel := context.WithTimeout(context.WithoutCancel(reqCtx), 5*time.Second)
	defer cancel()

	backoffs := []time.Duration{50 * time.Millisecond, 150 * time.Millisecond}
	var lastErr error
	for attempt := 0; attempt <= len(backoffs); attempt++ {
		err := h.store.SettleReservation(settleCtx, orgID, kind, idempotencyKey, outcome)
		if err == nil {
			return
		}
		lastErr = err
		if errors.Is(err, ErrReservationNotSettled) {
			// Row was already settled or reaped; retrying cannot change the outcome.
			break
		}
		if attempt < len(backoffs) {
			timer := time.NewTimer(backoffs[attempt])
			select {
			case <-settleCtx.Done():
				timer.Stop()
				lastErr = settleCtx.Err()
				attempt = len(backoffs)
			case <-timer.C:
			}
		}
	}
	if lastErr != nil {
		log.Printf("aiproxy: SettleReservation failed org=%s kind=%s key=%s state=%s: %v",
			orgID, kind, idempotencyKey, outcome.State, lastErr)
	}
}

func (h *Handler) authenticate(w http.ResponseWriter, r *http.Request) (PrincipalInfo, bool) {
	if h.extractWithErr != nil {
		principal, err := h.extractWithErr(r)
		if err != nil {
			if errors.Is(err, ErrForbidden) {
				writeProxyError(w, http.StatusForbidden, err.Error(), nil)
				return PrincipalInfo{}, false
			}
			writeProxyError(w, http.StatusUnauthorized, "Authentication required.", nil)
			return PrincipalInfo{}, false
		}
		if strings.TrimSpace(principal.OrgID) == "" {
			writeProxyError(w, http.StatusUnauthorized, "Authentication required.", nil)
			return PrincipalInfo{}, false
		}
		return principal, true
	}
	if h.extract == nil {
		writeProxyError(w, http.StatusUnauthorized, "Authentication required.", nil)
		return PrincipalInfo{}, false
	}
	principal, ok := h.extract(r)
	if !ok || strings.TrimSpace(principal.OrgID) == "" {
		writeProxyError(w, http.StatusUnauthorized, "Authentication required.", nil)
		return PrincipalInfo{}, false
	}
	return principal, true
}

func limitForPrincipal(p PrincipalInfo, kind QuotaKind) int {
	if p.LimitOverride != nil {
		if v, ok := p.LimitOverride[kind]; ok && v >= 0 {
			return v
		}
	}
	return TierMonthlyLimit(p.Tier, kind)
}

func marshalCanonicalRequest(req map[string]json.RawMessage) ([]byte, error) {
	keys := make([]string, 0, len(req))
	for k := range req {
		keys = append(keys, k)
	}
	sort.Strings(keys)

	var buf bytes.Buffer
	buf.WriteByte('{')
	for i, k := range keys {
		if i > 0 {
			buf.WriteByte(',')
		}
		kb, err := json.Marshal(k)
		if err != nil {
			return nil, err
		}
		buf.Write(kb)
		buf.WriteByte(':')
		trimmed := bytes.TrimSpace(req[k])
		if len(trimmed) == 0 {
			return nil, errors.New("empty json field")
		}
		buf.Write(trimmed)
	}
	buf.WriteByte('}')
	return buf.Bytes(), nil
}

var (
	retryAfterNum  = regexp.MustCompile(`^\d+(\.\d+)?$`)
	retryAfterDate = regexp.MustCompile(`^[A-Za-z0-9,:\- ]+$`)
)

// RedactSecrets delegates to security.RedactSecrets to strip known secret values,
// Google API keys, provider tokens, and Bearer tokens from upstream error strings.
func RedactSecrets(input string, knownSecrets ...string) string {
	return security.RedactSecrets(input, knownSecrets...)
}

func sanitizeRetryAfter(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" || len(trimmed) > 64 {
		return ""
	}
	if retryAfterNum.MatchString(trimmed) || retryAfterDate.MatchString(trimmed) {
		return trimmed
	}
	return ""
}

func setProxySecurityHeaders(w http.ResponseWriter) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Referrer-Policy", "no-referrer")
}

func writeProxyJSON(w http.ResponseWriter, status int, payload any, extraHeaders map[string]string) {
	setProxySecurityHeaders(w)
	for k, v := range extraHeaders {
		w.Header().Set(k, v)
	}
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func writeProxyError(w http.ResponseWriter, status int, msg string, extraHeaders map[string]string) {
	writeProxyJSON(w, status, map[string]any{
		"error": map[string]any{
			"code":    status,
			"message": msg,
		},
	}, extraHeaders)
}
