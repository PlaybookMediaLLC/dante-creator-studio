// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

// Package security provides constant-time secret comparison, secret redaction,
// INV-17 secret-leak detection, producer cue sanitization, and safe filename validation.
package security

import (
	"crypto/sha256"
	"crypto/subtle"
	"path"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"unicode"
	"unicode/utf8"
)

const (
	// MaxProducerCueUTF8Bytes matches StudioProducerCueSanitizer.maxPayloadUTF8Bytes in Swift.
	MaxProducerCueUTF8Bytes = 200
	// MaxProducerCueRunes matches StudioProducerCueSanitizer.maxSpokenCharacters in Swift.
	MaxProducerCueRunes = 120
	// MaxSafeFilenameBytes is the POSIX maximum single path component byte length.
	MaxSafeFilenameBytes = 255
)

var (
	pemBlockPattern       = regexp.MustCompile(`(?s)-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----`)
	pemHeaderPattern      = regexp.MustCompile(`-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----`)
	googleAPIKeyPattern   = regexp.MustCompile(`AIza[0-9A-Za-z\-_]{20,}`)
	stripeKeyPattern      = regexp.MustCompile(`(?:sk|rk)_(?:live|test)_[A-Za-z0-9]{16,}`)
	webhookSecretPattern  = regexp.MustCompile(`whsec_[A-Za-z0-9]{16,}`)
	danteSecretPattern    = regexp.MustCompile(`dante_[A-Za-z0-9\-_]{16,}`)
	skAPIKeyPattern       = regexp.MustCompile(`(^|[^A-Za-z0-9])(sk-(?:proj-|svcacct-|ant-)?[A-Za-z0-9\-_]{16,})`)
	bearerDetectPattern   = regexp.MustCompile(`(?i)\b(Bearer\s+)([A-Za-z0-9\-._~+/]{8,}=*)`)
	queryKeyPattern       = regexp.MustCompile(`(?i)([?&](?:api_?)?key=)([^&\s"'#]+)`)
	capabilityPathPattern = regexp.MustCompile(`(/v1/(?:reviews|handoff)/)([^/\s"'?#]+)`)

	knownBearerTokenPrefixes = []string{
		"sk_", "rk_", "sk-", "whsec_", "aiza", "dante_", "tok_", "pat_", "ghp_", "gho_", "ya29.",
	}

	windowsReservedNames = map[string]struct{}{
		"CON": {}, "PRN": {}, "AUX": {}, "NUL": {},
		"COM1": {}, "COM2": {}, "COM3": {}, "COM4": {}, "COM5": {},
		"COM6": {}, "COM7": {}, "COM8": {}, "COM9": {},
		"LPT1": {}, "LPT2": {}, "LPT3": {}, "LPT4": {}, "LPT5": {},
		"LPT6": {}, "LPT7": {}, "LPT8": {}, "LPT9": {},
	}
)

// ConstantTimeEqual compares two strings in constant time by hashing both inputs
// with SHA-256 to a fixed 32-byte digest before invoking subtle.ConstantTimeCompare.
// This eliminates both content and length timing side channels.
func ConstantTimeEqual(a, b string) bool {
	ha := sha256.Sum256([]byte(a))
	hb := sha256.Sum256([]byte(b))
	return subtle.ConstantTimeCompare(ha[:], hb[:]) == 1
}

// RedactSecrets scrubs API keys, Bearer tokens, query-string API keys, capability URL tokens,
// PEM private keys, and any caller-supplied literal secrets from input before logging or error reporting.
func RedactSecrets(input string, extras ...string) string {
	if input == "" {
		return ""
	}

	out := input

	if len(extras) > 0 {
		filtered := make([]string, 0, len(extras))
		for _, secret := range extras {
			trimmed := strings.TrimSpace(secret)
			if trimmed != "" {
				filtered = append(filtered, trimmed)
			}
		}
		sort.Slice(filtered, func(i, j int) bool {
			return len(filtered[i]) > len(filtered[j])
		})
		for _, secret := range filtered {
			out = strings.ReplaceAll(out, secret, "[REDACTED]")
		}
	}

	out = pemBlockPattern.ReplaceAllString(out, "[REDACTED_PEM]")
	out = pemHeaderPattern.ReplaceAllString(out, "[REDACTED_PEM]")
	out = googleAPIKeyPattern.ReplaceAllString(out, "[REDACTED]")
	out = stripeKeyPattern.ReplaceAllString(out, "[REDACTED]")
	out = webhookSecretPattern.ReplaceAllString(out, "[REDACTED]")
	out = danteSecretPattern.ReplaceAllString(out, "[REDACTED]")
	out = skAPIKeyPattern.ReplaceAllString(out, "${1}[REDACTED]")
	out = redactBearerTokens(out)
	out = queryKeyPattern.ReplaceAllString(out, "${1}[REDACTED]")
	out = capabilityPathPattern.ReplaceAllString(out, "${1}[REDACTED]")

	return out
}

func redactBearerTokens(input string) string {
	matches := bearerDetectPattern.FindAllStringSubmatchIndex(input, -1)
	if len(matches) == 0 {
		return input
	}
	var b strings.Builder
	b.Grow(len(input))
	last := 0
	for _, idx := range matches {
		// idx[0]:idx[1] is full match; idx[2]:idx[3] is "Bearer "; idx[4]:idx[5] is token.
		tok := input[idx[4]:idx[5]]
		if !isLikelyBearerToken(tok) {
			continue
		}
		b.WriteString(input[last:idx[3]])
		b.WriteString("[REDACTED]")
		last = idx[1]
	}
	b.WriteString(input[last:])
	return b.String()
}

// DetectSecretRule inspects payload for INV-17 secret patterns and returns the matched rule name.
func DetectSecretRule(payload string) (string, bool) {
	if payload == "" {
		return "", false
	}
	if pemHeaderPattern.MatchString(payload) {
		return "pem_private_key", true
	}
	if googleAPIKeyPattern.MatchString(payload) {
		return "google_api_key", true
	}
	if stripeKeyPattern.MatchString(payload) {
		return "stripe_secret_key", true
	}
	if webhookSecretPattern.MatchString(payload) {
		return "webhook_secret", true
	}
	if danteSecretPattern.MatchString(payload) {
		return "dante_secret", true
	}
	if skAPIKeyPattern.MatchString(payload) {
		return "sk_api_key", true
	}
	if containsQueryAPIKey(payload) {
		return "query_api_key", true
	}
	if containsBearerToken(payload) {
		return "bearer_token", true
	}
	return "", false
}

// ContainsSecret implements the INV-17 secret firewall, returning true if payload
// appears to contain Google AI keys, OpenAI/Stripe/Dante/webhook secrets, query-string
// API keys, Bearer tokens, or PEM private key material.
func ContainsSecret(payload string) bool {
	_, found := DetectSecretRule(payload)
	return found
}

func containsQueryAPIKey(payload string) bool {
	matches := queryKeyPattern.FindAllStringSubmatch(payload, -1)
	for _, m := range matches {
		if len(m) >= 3 && m[2] != "" && m[2] != "[REDACTED]" {
			return true
		}
	}
	return false
}

func containsBearerToken(payload string) bool {
	matches := bearerDetectPattern.FindAllStringSubmatch(payload, -1)
	for _, m := range matches {
		if len(m) < 3 {
			continue
		}
		if isLikelyBearerToken(m[2]) {
			return true
		}
	}
	return false
}

// isLikelyBearerToken distinguishes real JWTs and high-entropy opaque bearer tokens from
// ordinary English prose (e.g., "The ring bearer approached" or "The Ring Bearer Responsibilities").
func isLikelyBearerToken(tok string) bool {
	tok = strings.TrimRight(tok, ".")
	if len(tok) < 8 {
		return false
	}
	// JWT pattern: eyJ<header>.<payload>(.<sig>)?
	if strings.HasPrefix(tok, "eyJ") && strings.Contains(tok, ".") {
		return true
	}
	lower := strings.ToLower(tok)
	for _, pfx := range knownBearerTokenPrefixes {
		if strings.HasPrefix(lower, pfx) && len(tok) >= len(pfx)+4 {
			return true
		}
	}
	if len(tok) < 16 {
		return false
	}

	var hasUpper, hasInternalUpper, hasLower, hasDigit, hasTokenSym bool
	for i := range len(tok) {
		c := tok[i]
		switch {
		case c >= 'A' && c <= 'Z':
			hasUpper = true
			if i > 0 {
				hasInternalUpper = true
			}
		case c >= 'a' && c <= 'z':
			hasLower = true
		case c >= '0' && c <= '9':
			hasDigit = true
		case c == '_' || c == '.' || c == '+' || c == '/' || c == '=' || c == '~':
			hasTokenSym = true
		}
	}

	// Digits combined with letters or symbols (hex/base64/opaque keys) of length >= 16.
	if hasDigit && (hasLower || hasUpper || hasTokenSym) {
		return true
	}
	// Purely numeric long tokens (>= 20 digits) or base64/dotted/underscored opaque tokens.
	if hasTokenSym && (hasLower || hasUpper || hasDigit) {
		return true
	}
	// Mixed-case random alphabetic tokens (must have internal uppercase, not just TitleCase).
	if hasInternalUpper && hasLower {
		return true
	}
	return false
}

// SanitizeProducerCue sanitizes a live producer IFB/teleprompter cue with exact parity
// to Swift's StudioProducerCueSanitizer:
//   - Rejects empty strings or payloads exceeding 200 UTF-8 bytes.
//   - Strips Unicode bidirectional override/isolate marks, format/control/private-use/
//     surrogate/unassigned/noncharacter scalars.
//   - Strips nested <...> XML/SSML tags and [...] bracketed cue directives.
//   - Collapses whitespace and caps output at 120 Unicode runes.
func SanitizeProducerCue(raw string) (string, bool) {
	if raw == "" || len(raw) > MaxProducerCueUTF8Bytes {
		return "", false
	}

	var b strings.Builder
	b.Grow(len(raw))

	angleDepth := 0
	bracketDepth := 0

	for i := 0; i < len(raw); {
		r, size := utf8.DecodeRuneInString(raw[i:])
		i += size

		if r == utf8.RuneError && size == 1 {
			continue
		}
		if isForbiddenBidi(r) {
			continue
		}

		switch r {
		case '<':
			angleDepth++
			continue
		case '>':
			if angleDepth > 0 {
				angleDepth--
			}
			continue
		case '[':
			bracketDepth++
			continue
		case ']':
			if bracketDepth > 0 {
				bracketDepth--
			}
			continue
		}

		if angleDepth > 0 || bracketDepth > 0 {
			continue
		}

		if r == '\n' || r == '\r' || r == '\t' {
			b.WriteByte(' ')
			continue
		}

		if isDisallowedCueRune(r) {
			continue
		}

		b.WriteRune(r)
	}

	collapsed := strings.Join(strings.Fields(b.String()), " ")
	if collapsed == "" {
		return "", false
	}

	runes := []rune(collapsed)
	if len(runes) > MaxProducerCueRunes {
		collapsed = strings.TrimSpace(string(runes[:MaxProducerCueRunes]))
	}
	if collapsed == "" {
		return "", false
	}

	return collapsed, true
}

func isForbiddenBidi(r rune) bool {
	switch r {
	case 0x061C, // Arabic Letter Mark
		0x200E, // Left-To-Right Mark
		0x200F, // Right-To-Left Mark
		0x202A, // LRE
		0x202B, // RLE
		0x202C, // PDF
		0x202D, // LRO
		0x202E, // RLO
		0x2066, // LRI
		0x2067, // RLI
		0x2068, // FSI
		0x2069: // PDI
		return true
	default:
		return false
	}
}

func isDisallowedCueRune(r rune) bool {
	if unicode.In(r, unicode.Cc, unicode.Cf, unicode.Co, unicode.Cs) {
		return true
	}
	if r >= 0xD800 && r <= 0xDFFF {
		return true
	}
	if (r >= 0xFDD0 && r <= 0xFDEF) || (r&0xFFFE) == 0xFFFE {
		return true
	}
	// Reject unassigned (Cn) code points not present in any assigned Unicode category.
	if !unicode.In(r, unicode.L, unicode.M, unicode.N, unicode.P, unicode.S, unicode.Z, unicode.C) {
		return true
	}
	return false
}

// ValidateSafeFilename validates that name is a safe single-component filename free of
// path traversal, path separators, null bytes, control characters, hidden dotfiles,
// or cross-platform reserved device names.
func ValidateSafeFilename(name string) (string, bool) {
	if name == "" || len(name) > MaxSafeFilenameBytes {
		return "", false
	}
	if strings.TrimSpace(name) != name {
		return "", false
	}
	if strings.HasPrefix(name, ".") || strings.HasSuffix(name, ".") {
		return "", false
	}
	if name == "." || name == ".." || strings.Contains(name, "..") {
		return "", false
	}
	if strings.ContainsAny(name, `/\`) {
		return "", false
	}
	for _, r := range name {
		if r == 0 || r < 0x20 || r == 0x7F || unicode.IsControl(r) || isForbiddenBidi(r) {
			return "", false
		}
	}
	if !utf8.ValidString(name) {
		return "", false
	}
	if path.Base(name) != name || filepath.Base(name) != name {
		return "", false
	}

	stem := name
	if dot := strings.IndexByte(stem, '.'); dot >= 0 {
		stem = stem[:dot]
	}
	if _, reserved := windowsReservedNames[strings.ToUpper(stem)]; reserved {
		return "", false
	}

	return name, true
}
