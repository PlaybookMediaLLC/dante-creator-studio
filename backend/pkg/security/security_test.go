// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package security

import (
	"strings"
	"testing"
)

func TestConstantTimeEqual(t *testing.T) {
	t.Parallel()

	cases := []struct {
		name string
		a, b string
		want bool
	}{
		{name: "identical", a: "secret-pin-123456", b: "secret-pin-123456", want: true},
		{name: "different_last_char", a: "123456", b: "123457", want: false},
		{name: "different_lengths", a: "short", b: "much-longer-secret", want: false},
		{name: "empty_both", a: "", b: "", want: true},
		{name: "empty_vs_nonempty", a: "", b: "x", want: false},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			if got := ConstantTimeEqual(tc.a, tc.b); got != tc.want {
				t.Fatalf("ConstantTimeEqual(%q, %q) = %v, want %v", tc.a, tc.b, got, tc.want)
			}
		})
	}
}

func TestRedactSecrets(t *testing.T) {
	t.Parallel()

	googleKey := "AIza" + "SyD4ExampleKey1234567890abcdefghijk"
	openaiKey := "sk-" + "proj-abc1234567890defghijklmnop"
	stripeKey := "sk_" + "live_51Nexample1234567890abcdef"
	webhookSecret := "whsec" + "_abcdef1234567890abcdef12"
	pemKey := "-----BEGIN " + "PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSj\n-----END " + "PRIVATE KEY-----"
	extraSecret := "super-custom-secret-value"

	input := strings.Join([]string{
		"google=" + googleKey,
		"openai=" + openaiKey,
		"stripe=" + stripeKey,
		"wh=" + webhookSecret,
		"Authorization: Bearer eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJ1MSJ9.sig123",
		"https://generativelanguage.googleapis.com/v1/models?key=my-query-secret&foo=bar",
		"GET /v1/reviews/capReviewSecretToken123456 HTTP/1.1",
		"GET /v1/handoff/capHandoffSecretToken789012?file=captions.srt HTTP/1.1",
		"dante=" + "dante_" + "liveTokenSecret9876543210",
		"underscored=_" + stripeKey,
		"pem=" + pemKey,
		"custom=" + extraSecret,
	}, "\n")

	got := RedactSecrets(input, extraSecret, "short-sub")

	for _, leaked := range []string{
		googleKey,
		openaiKey,
		stripeKey,
		webhookSecret,
		"eyJhbGciOiJFUzI1NiJ9",
		"my-query-secret",
		"capReviewSecretToken123456",
		"capHandoffSecretToken789012",
		"liveTokenSecret9876543210",
		"MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSj",
		extraSecret,
	} {
		if strings.Contains(got, leaked) {
			t.Fatalf("RedactSecrets leaked %q in output:\n%s", leaked, got)
		}
	}

	if !strings.Contains(got, "/v1/reviews/[REDACTED]") {
		t.Fatalf("expected /v1/reviews capability token redaction:\n%s", got)
	}
	if !strings.Contains(got, "/v1/handoff/[REDACTED]?file=captions.srt") {
		t.Fatalf("expected /v1/handoff capability token redaction preserving query:\n%s", got)
	}

	if !strings.Contains(got, "Authorization: Bearer [REDACTED]") {
		t.Fatalf("expected Bearer redaction marker in output:\n%s", got)
	}
	if !strings.Contains(got, "?key=[REDACTED]&foo=bar") {
		t.Fatalf("expected query key redaction preserving other params:\n%s", got)
	}
	if !strings.Contains(got, "[REDACTED_PEM]") {
		t.Fatalf("expected PEM redaction marker in output:\n%s", got)
	}

	// Verify idempotency.
	if second := RedactSecrets(got, extraSecret); second != got {
		t.Fatalf("RedactSecrets not idempotent:\nfirst:  %s\nsecond: %s", got, second)
	}
}

func TestContainsSecret(t *testing.T) {
	t.Parallel()

	positive := []struct {
		name    string
		payload string
	}{
		{name: "google_ai_key", payload: `{"note":"key is ` + "AIza" + `SyD4ExampleKey1234567890abcdefghijk"}`},
		{name: "openai_sk", payload: `{"api":"` + "sk-" + `1234567890abcdef1234"}`},
		{name: "openai_sk_proj", payload: `{"api":"` + "sk-" + `proj-1234567890abcdef1234"}`},
		{name: "stripe_live", payload: `{"stripe":"` + "sk_" + `live_51Nexample1234567890abcdef"}`},
		{name: "stripe_test", payload: `{"stripe":"` + "sk_" + `test_51Nexample1234567890abcdef"}`},
		{name: "stripe_leading_underscore", payload: `{"stripe":"_` + "sk_" + `live_51Nexample1234567890abcdef"}`},
		{name: "stripe_rk_leading_underscore", payload: `{"stripe":"prefix_` + "rk_" + `live_51Nexample1234567890abcdef"}`},
		{name: "sk_dash_leading_underscore", payload: `{"openai":"_` + "sk-" + `1234567890abcdef1234"}`},
		{name: "stripe_webhook", payload: `{"wh":"` + "whsec" + `_abcdef1234567890abcdef"}`},
		{name: "stripe_webhook_leading_underscore", payload: `{"wh":"my_` + "whsec" + `_abcdef1234567890abcdef"}`},
		{name: "dante_prefix_token", payload: `{"tok":"_` + "dante_" + `abcdef1234567890abcdef"}`},
		{name: "query_api_key", payload: `https://api.example.com/v1/data?api_key=mySecretQueryKey99`},
		{name: "bearer_jwt", payload: `Authorization: Bearer eyJhbGciOiJFZERTQSJ9.eyJzdWIiOiIxMjMifQ.abcdef1234`},
		{name: "bearer_opaque", payload: `header: bearer tok_live_9876543210`},
		{name: "bearer_high_entropy", payload: `Authorization: Bearer a1b2c3d4e5f67890abcd`},
		{name: "pem_private_key", payload: "-----BEGIN " + "EC PRIVATE KEY-----\nMHcCAQEE...\n-----END " + "EC PRIVATE KEY-----"},
	}

	for _, tc := range positive {
		t.Run("detect_"+tc.name, func(t *testing.T) {
			t.Parallel()
			if !ContainsSecret(tc.payload) {
				t.Fatalf("ContainsSecret(%q) = false, want true", tc.payload)
			}
		})
	}

	negative := []struct {
		name    string
		payload string
	}{
		{name: "empty", payload: ""},
		{name: "normal_script", payload: "Welcome back creators! Today we test camera framing and teleprompter pacing."},
		{name: "prose_bearer_of_news", payload: "I hate to be the bearer of bad news, or bearer responsibilities today."},
		{name: "prose_ring_bearer", payload: "The ring bearer approached the altar slowly."},
		{name: "prose_ring_bearer_titlecase", payload: "The Ring Bearer Approached The Stage."},
		{name: "prose_bearer_hyphenated", payload: "We are the bearer of-good-news-today."},
		{name: "redacted_bearer", payload: "Authorization: Bearer [REDACTED]"},
		{name: "redacted_query_key", payload: "https://api.example.com/v1/data?key=[REDACTED]"},
		{name: "hyphenated_word_ending_sk", payload: "We are doing risk-adjusted-portfolio-planning for 2026."},
		{name: "public_cert_not_private", payload: "-----BEGIN PUBLIC KEY-----\nMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE...\n-----END PUBLIC KEY-----"},
	}

	for _, tc := range negative {
		t.Run("allow_"+tc.name, func(t *testing.T) {
			t.Parallel()
			if ContainsSecret(tc.payload) {
				t.Fatalf("ContainsSecret(%q) = true, want false", tc.payload)
			}
		})
	}
}

func TestSanitizeProducerCueSwiftParity(t *testing.T) {
	t.Parallel()

	cases := []struct {
		name   string
		raw    string
		want   string
		wantOK bool
	}{
		{
			name:   "plain_cue",
			raw:    "Slow down slightly",
			want:   "Slow down slightly",
			wantOK: true,
		},
		{
			name:   "strips_xml_and_brackets",
			raw:    `Look <break time="5s"/> at [pause 3s] camera`,
			want:   "Look at camera",
			wantOK: true,
		},
		{
			name:   "strips_nested_tags",
			raw:    "Start <outer <inner>> here [cue [nested]] now",
			want:   "Start here now",
			wantOK: true,
		},
		{
			name:   "strips_bidi_and_control",
			raw:    "Smile \u202Enow\u202C\x07",
			want:   "Smile now",
			wantOK: true,
		},
		{
			name:   "strips_zero_width_format_chars",
			raw:    "Slow\u200B down\uFEFF\u2060",
			want:   "Slow down",
			wantOK: true,
		},
		{
			name:   "rejects_only_zero_width",
			raw:    "\u200B\uFEFF\u2060",
			want:   "",
			wantOK: false,
		},
		{
			name:   "rejects_over_200_utf8_bytes",
			raw:    strings.Repeat("a", 201),
			want:   "",
			wantOK: false,
		},
		{
			name:   "truncates_to_120_runes_within_200_bytes",
			raw:    strings.Repeat("b", 150),
			want:   strings.Repeat("b", 120),
			wantOK: true,
		},
		{
			name:   "rejects_empty_after_stripping_tags",
			raw:    "<speak>[pause 2s]</speak>",
			want:   "",
			wantOK: false,
		},
		{
			name:   "collapses_newlines_tabs",
			raw:    "Hold\t\tfor\n\n  beat",
			want:   "Hold for beat",
			wantOK: true,
		},
		{
			name:   "strips_private_use_and_noncharacter",
			raw:    "Cue \uE000ok\uFDD0!",
			want:   "Cue ok!",
			wantOK: true,
		},
		{
			name:   "rejects_empty",
			raw:    "",
			want:   "",
			wantOK: false,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			got, ok := SanitizeProducerCue(tc.raw)
			if ok != tc.wantOK || got != tc.want {
				t.Fatalf("SanitizeProducerCue(%q) = (%q, %v), want (%q, %v)", tc.raw, got, ok, tc.want, tc.wantOK)
			}
		})
	}
}

func TestValidateSafeFilename(t *testing.T) {
	t.Parallel()

	valid := []string{
		"episode-12_final.fcpxml",
		"captions.srt",
		"Dante Handoff Pack v2.zip",
		"report-2026.json",
	}
	for _, name := range valid {
		t.Run("valid_"+name, func(t *testing.T) {
			t.Parallel()
			got, ok := ValidateSafeFilename(name)
			if !ok || got != name {
				t.Fatalf("ValidateSafeFilename(%q) = (%q, %v), want (%q, true)", name, got, ok, name)
			}
		})
	}

	invalid := []string{
		"",
		"   ",
		".env",
		".gitignore",
		".",
		"..",
		"../secret.txt",
		"dir/file.txt",
		`dir\file.txt`,
		"foo..bar.txt",
		"null\x00byte.txt",
		"ctrl\nname.txt",
		" leading-space.txt",
		"trailing-dot.",
		"CON.txt",
		"nul",
		strings.Repeat("a", 256),
	}
	for _, name := range invalid {
		t.Run("invalid", func(t *testing.T) {
			t.Parallel()
			if got, ok := ValidateSafeFilename(name); ok || got != "" {
				t.Fatalf("ValidateSafeFilename(%q) = (%q, %v), want (\"\", false)", name, got, ok)
			}
		})
	}
}
