// SPDX-License-Identifier: Apache-2.0

package billing

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"embed"
	"encoding/asn1"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"math/big"
	"strings"
	"time"
)

//go:embed certs/*.cer
var embeddedAppleRootCAs embed.FS

// appleRootCAG3SHA256 is the pinned SHA-256 fingerprint of Apple Root CA - G3.
const appleRootCAG3SHA256 = "63343abfb89a6a03ebb57e9b3f5fa7be7c4f5c756f3017b3a8c488c3653e9179"

var (
	// ErrInvalidAppleJWS indicates a StoreKit 2 JWS token is malformed or fails verification.
	ErrInvalidAppleJWS = errors.New("invalid Apple StoreKit 2 JWS")
	// ErrAppleVerifierNotConfigured indicates neither trusted Apple roots nor a pinned ECDSA key is configured.
	ErrAppleVerifierNotConfigured = errors.New("apple StoreKit 2 JWS verifier is not configured")
	// ErrUntrustedAppleCertChain indicates the JWS x5c certificate chain failed X.509 validation.
	ErrUntrustedAppleCertChain = errors.New("apple JWS certificate chain failed verification")

	// Apple StoreKit 2 certificate extension OIDs (Apple App Store Receipt / JWS signing hierarchy).
	appleStoreKitLeafOID         = asn1.ObjectIdentifier{1, 2, 840, 113635, 100, 6, 11, 1}
	appleStoreKitIntermediateOID = asn1.ObjectIdentifier{1, 2, 840, 113635, 100, 6, 2, 1}
)

// AppleJWSVerifierConfig controls how VerifyAppleJWS validates ES256 StoreKit 2 JWS tokens.
// At least one of RootCAs (for x5c chain validation) or PinnedPublicKey must be provided.
type AppleJWSVerifierConfig struct {
	RootCAs             *x509.CertPool
	PinnedPublicKey     *ecdsa.PublicKey
	ExpectedBundle      string
	ExpectedEnvironment string // Defaults to "Production"; set to "Sandbox" only in explicit sandbox configs.
	ExpectedAppAppleID  int64  // Optional; when > 0, notification.Data.AppAppleID must match.
	SkipAppleOIDCheck   bool   // Test-only escape hatch when verifying against custom certs without Apple OIDs.
}

// PinnedAppleRootCAs returns a fresh x509.CertPool containing ONLY Apple's embedded
// pinned Root CAs (Apple Root CA - G3 and G2). It NEVER falls back to x509.SystemCertPool
// and fails closed if any certificate fails to parse or if Apple Root CA - G3 is absent.
func PinnedAppleRootCAs() (*x509.CertPool, error) {
	return loadPinnedAppleRootCAs(embeddedAppleRootCAs)
}

func loadPinnedAppleRootCAs(certFS fs.FS) (*x509.CertPool, error) {
	entries, err := fs.Glob(certFS, "certs/*.cer")
	if err != nil {
		return nil, fmt.Errorf("%w: glob embedded Apple Root CAs: %w", ErrAppleVerifierNotConfigured, err)
	}
	pool := x509.NewCertPool()
	loaded := 0
	foundG3 := false
	for _, name := range entries {
		der, err := fs.ReadFile(certFS, name)
		if err != nil {
			return nil, fmt.Errorf("%w: read embedded Apple Root CA %q: %w", ErrAppleVerifierNotConfigured, name, err)
		}
		cert, err := x509.ParseCertificate(der)
		if err != nil {
			return nil, fmt.Errorf("%w: parse embedded Apple Root CA %q: %w", ErrAppleVerifierNotConfigured, name, err)
		}
		sum := sha256.Sum256(cert.Raw)
		if strings.EqualFold(hex.EncodeToString(sum[:]), appleRootCAG3SHA256) {
			foundG3 = true
		}
		pool.AddCert(cert)
		loaded++
	}
	if loaded == 0 || !foundG3 {
		return nil, fmt.Errorf("%w: embedded Apple Root CA - G3 trust anchor missing (loaded=%d)", ErrAppleVerifierNotConfigured, loaded)
	}
	return pool, nil
}

// NewAppleStoreKitVerifier builds a production AppleJWSVerifierConfig using the provided
// environment ("Production" or "Sandbox"), optional App Store appAppleId, optional bundle ID,
// and optional root CA pool override. When rootCAs is nil, an exclusive pool containing ONLY
// Apple's pinned Root CAs (never x509.SystemCertPool) is used.
func NewAppleStoreKitVerifier(environment string, appAppleID int64, bundleID string, rootCAs *x509.CertPool) (AppleJWSVerifierConfig, error) {
	env := strings.TrimSpace(environment)
	if env == "" {
		env = "Production"
	}
	roots := rootCAs
	if roots == nil {
		var err error
		roots, err = PinnedAppleRootCAs()
		if err != nil {
			return AppleJWSVerifierConfig{}, err
		}
	}
	return AppleJWSVerifierConfig{
		RootCAs:             roots,
		ExpectedBundle:      strings.TrimSpace(bundleID),
		ExpectedEnvironment: env,
		ExpectedAppAppleID:  appAppleID,
	}, nil
}

// AppleJWSHeader represents the protected header of a StoreKit 2 JWS payload.
type AppleJWSHeader struct {
	Alg string   `json:"alg"`
	X5C []string `json:"x5c,omitempty"`
}

// AppleNotificationPayload is the decoded payload of an App Store Server Notification v2.
type AppleNotificationPayload struct {
	NotificationType string                  `json:"notificationType"`
	Subtype          string                  `json:"subtype,omitempty"`
	NotificationUUID string                  `json:"notificationUUID"`
	Version          string                  `json:"version,omitempty"`
	SignedDate       int64                   `json:"signedDate,omitempty"`
	Data             AppleNotificationV2Data `json:"data"`
}

// AppleNotificationV2Data carries the nested signed transaction and renewal JWS strings.
type AppleNotificationV2Data struct {
	AppAppleID            int64  `json:"appAppleId,omitempty"`
	BundleID              string `json:"bundleId"`
	Environment           string `json:"environment,omitempty"`
	SignedTransactionInfo string `json:"signedTransactionInfo"`
	SignedRenewalInfo     string `json:"signedRenewalInfo,omitempty"`
}

// AppleTransactionInfo is the decoded payload of a StoreKit 2 signedTransactionInfo JWS.
type AppleTransactionInfo struct {
	TransactionID         string `json:"transactionId"`
	OriginalTransactionID string `json:"originalTransactionId"`
	ProductID             string `json:"productId"`
	BundleID              string `json:"bundleId"`
	AppAccountToken       string `json:"appAccountToken,omitempty"`
	PurchaseDate          int64  `json:"purchaseDate,omitempty"`
	ExpiresDate           int64  `json:"expiresDate,omitempty"`
	RevocationDate        int64  `json:"revocationDate,omitempty"`
	Environment           string `json:"environment,omitempty"`
}

// VerifiedAppleNotification bundles the verified outer notification and verified inner transaction.
type VerifiedAppleNotification struct {
	Notification AppleNotificationPayload
	Transaction  AppleTransactionInfo
}

// VerifyAppleJWS verifies a compact ES256 StoreKit 2 JWS string and unmarshals its payload into dst.
// It fails closed on unsupported algorithms, missing trust anchors, invalid x5c chains, or bad signatures.
func VerifyAppleJWS(jwsToken string, cfg AppleJWSVerifierConfig, now time.Time, dst any) error {
	if cfg.RootCAs == nil && cfg.PinnedPublicKey == nil {
		return ErrAppleVerifierNotConfigured
	}

	parts := strings.Split(strings.TrimSpace(jwsToken), ".")
	if len(parts) != 3 {
		return fmt.Errorf("%w: expected 3 JWS segments", ErrInvalidAppleJWS)
	}

	headerBytes, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return fmt.Errorf("%w: invalid header encoding", ErrInvalidAppleJWS)
	}

	var header AppleJWSHeader
	if err := json.Unmarshal(headerBytes, &header); err != nil {
		return fmt.Errorf("%w: invalid header json", ErrInvalidAppleJWS)
	}
	if header.Alg != "ES256" {
		return fmt.Errorf("%w: unsupported alg %q", ErrInvalidAppleJWS, header.Alg)
	}

	pubKey, err := resolveAppleJWSPublicKey(header, cfg, now)
	if err != nil {
		return err
	}

	sigBytes, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil || len(sigBytes) != 64 {
		return fmt.Errorf("%w: invalid ES256 signature length", ErrInvalidAppleJWS)
	}

	signingInput := parts[0] + "." + parts[1]
	digest := sha256.Sum256([]byte(signingInput))

	r := new(big.Int).SetBytes(sigBytes[:32])
	s := new(big.Int).SetBytes(sigBytes[32:])
	if !ecdsa.Verify(pubKey, digest[:], r, s) {
		return fmt.Errorf("%w: signature mismatch", ErrInvalidAppleJWS)
	}

	payloadBytes, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return fmt.Errorf("%w: invalid payload encoding", ErrInvalidAppleJWS)
	}
	if err := json.Unmarshal(payloadBytes, dst); err != nil {
		return fmt.Errorf("%w: invalid payload json", ErrInvalidAppleJWS)
	}

	return nil
}

// VerifyAppleNotification verifies both the outer App Store Server Notification v2 JWS and the nested
// signedTransactionInfo JWS, enforcing optional bundle ID matching.
func VerifyAppleNotification(signedPayload string, cfg AppleJWSVerifierConfig, now time.Time) (*VerifiedAppleNotification, error) {
	var notification AppleNotificationPayload
	if err := VerifyAppleJWS(signedPayload, cfg, now, &notification); err != nil {
		return nil, err
	}
	if strings.TrimSpace(notification.NotificationUUID) == "" {
		return nil, fmt.Errorf("%w: missing notificationUUID", ErrInvalidAppleJWS)
	}
	if strings.TrimSpace(notification.Data.SignedTransactionInfo) == "" {
		return nil, fmt.Errorf("%w: missing signedTransactionInfo", ErrInvalidAppleJWS)
	}

	var tx AppleTransactionInfo
	if err := VerifyAppleJWS(notification.Data.SignedTransactionInfo, cfg, now, &tx); err != nil {
		return nil, err
	}

	if cfg.ExpectedBundle != "" {
		if notification.Data.BundleID != cfg.ExpectedBundle || tx.BundleID != cfg.ExpectedBundle {
			return nil, fmt.Errorf("%w: bundleId mismatch", ErrInvalidAppleJWS)
		}
	}

	expectedEnv := strings.TrimSpace(cfg.ExpectedEnvironment)
	if expectedEnv == "" {
		expectedEnv = "Production"
	}
	if !strings.EqualFold(strings.TrimSpace(notification.Data.Environment), expectedEnv) ||
		!strings.EqualFold(strings.TrimSpace(tx.Environment), expectedEnv) {
		return nil, fmt.Errorf("%w: environment mismatch (expected %q)", ErrInvalidAppleJWS, expectedEnv)
	}
	if cfg.ExpectedAppAppleID > 0 && notification.Data.AppAppleID != cfg.ExpectedAppAppleID {
		return nil, fmt.Errorf("%w: appAppleId mismatch", ErrInvalidAppleJWS)
	}

	return &VerifiedAppleNotification{
		Notification: notification,
		Transaction:  tx,
	}, nil
}

// SignAppleJWS creates an ES256 compact JWS string for payload using key and an optional DER x5c chain.
func SignAppleJWS(payload any, key *ecdsa.PrivateKey, x5cDER [][]byte) (string, error) {
	if key == nil || key.Curve != elliptic.P256() {
		return "", errors.New("ES256 signing requires a P-256 ECDSA private key")
	}

	hdr := AppleJWSHeader{Alg: "ES256"}
	if len(x5cDER) > 0 {
		hdr.X5C = make([]string, len(x5cDER))
		for i, der := range x5cDER {
			hdr.X5C[i] = base64.StdEncoding.EncodeToString(der)
		}
	}

	hdrBytes, err := json.Marshal(hdr)
	if err != nil {
		return "", err
	}
	payloadBytes, err := json.Marshal(payload)
	if err != nil {
		return "", err
	}

	signingInput := base64.RawURLEncoding.EncodeToString(hdrBytes) + "." + base64.RawURLEncoding.EncodeToString(payloadBytes)
	digest := sha256.Sum256([]byte(signingInput))

	r, s, err := ecdsa.Sign(rand.Reader, key, digest[:])
	if err != nil {
		return "", err
	}

	sig := make([]byte, 64)
	r.FillBytes(sig[:32])
	s.FillBytes(sig[32:])

	return signingInput + "." + base64.RawURLEncoding.EncodeToString(sig), nil
}

func resolveAppleJWSPublicKey(header AppleJWSHeader, cfg AppleJWSVerifierConfig, now time.Time) (*ecdsa.PublicKey, error) {
	if len(header.X5C) > 0 && cfg.RootCAs != nil {
		if len(header.X5C) != 3 {
			return nil, fmt.Errorf("%w: x5c chain must contain exactly 3 certificates (leaf, intermediate, root)", ErrUntrustedAppleCertChain)
		}
		certs := make([]*x509.Certificate, 0, len(header.X5C))
		for _, encodedCert := range header.X5C {
			der, err := base64.StdEncoding.DecodeString(encodedCert)
			if err != nil {
				return nil, fmt.Errorf("%w: malformed x5c entry", ErrUntrustedAppleCertChain)
			}
			cert, err := x509.ParseCertificate(der)
			if err != nil {
				return nil, fmt.Errorf("%w: invalid x5c certificate", ErrUntrustedAppleCertChain)
			}
			certs = append(certs, cert)
		}

		leaf, intermediate := certs[0], certs[1]
		if leaf.IsCA {
			return nil, fmt.Errorf("%w: leaf certificate must not be a CA", ErrUntrustedAppleCertChain)
		}
		if leaf.KeyUsage&x509.KeyUsageDigitalSignature == 0 {
			return nil, fmt.Errorf("%w: leaf certificate missing digitalSignature key usage", ErrUntrustedAppleCertChain)
		}
		if !intermediate.IsCA {
			return nil, fmt.Errorf("%w: intermediate certificate must be a CA", ErrUntrustedAppleCertChain)
		}
		if !cfg.SkipAppleOIDCheck {
			if !certHasExtensionOID(leaf, appleStoreKitLeafOID) {
				return nil, fmt.Errorf("%w: leaf certificate missing Apple StoreKit OID", ErrUntrustedAppleCertChain)
			}
			if !certHasExtensionOID(intermediate, appleStoreKitIntermediateOID) {
				return nil, fmt.Errorf("%w: intermediate certificate missing Apple StoreKit OID", ErrUntrustedAppleCertChain)
			}
		}

		intermediates := x509.NewCertPool()
		intermediates.AddCert(intermediate)
		verifyOpts := x509.VerifyOptions{
			Roots:         cfg.RootCAs,
			Intermediates: intermediates,
			CurrentTime:   now.UTC(),
			KeyUsages:     []x509.ExtKeyUsage{x509.ExtKeyUsageAny},
		}
		if _, err := leaf.Verify(verifyOpts); err != nil {
			return nil, fmt.Errorf("%w: %w", ErrUntrustedAppleCertChain, err)
		}

		pubKey, ok := leaf.PublicKey.(*ecdsa.PublicKey)
		if !ok || pubKey.Curve != elliptic.P256() {
			return nil, fmt.Errorf("%w: leaf cert key is not P-256 ECDSA", ErrInvalidAppleJWS)
		}
		return pubKey, nil
	}

	if cfg.PinnedPublicKey != nil {
		if cfg.PinnedPublicKey.Curve != elliptic.P256() {
			return nil, fmt.Errorf("%w: pinned key is not P-256 ECDSA", ErrInvalidAppleJWS)
		}
		return cfg.PinnedPublicKey, nil
	}

	return nil, fmt.Errorf("%w: missing x5c chain for root verification", ErrUntrustedAppleCertChain)
}

func certHasExtensionOID(cert *x509.Certificate, oid asn1.ObjectIdentifier) bool {
	for _, ext := range cert.Extensions {
		if ext.Id.Equal(oid) {
			return true
		}
	}
	return false
}
