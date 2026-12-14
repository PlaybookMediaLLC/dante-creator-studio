// Copyright 2018 Stefan Prodan (podinfo SRE foundation).
// Copyright 2026 Playbook Interactive Media LLC (Dante for Creators).
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/jackc/pgx/v5/stdlib"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/redis/go-redis/v9"
	"github.com/spf13/pflag"
	"github.com/spf13/viper"
	"go.uber.org/zap"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/aiproxy"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/auth"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/billing"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/director"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/entmw"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/handoff"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/org"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/reviews"
	dantesync "github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/sync"
	dantegrpc "github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/api/grpc"
	dantehttp "github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/api/http"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/signals"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/version"
)

func main() {
	fs := pflag.NewFlagSet("dante-api", pflag.ContinueOnError)
	fs.String("host", "", "HTTP/gRPC bind host")
	fs.String("port", "9898", "HTTP listen port")
	fs.String("grpc-port", "9999", "gRPC listen port (set to \"0\" to disable)")
	fs.Bool("use-ent", true, "Enable Ent ORM with full hook & query interceptor middleware stack (required in prod when --require-prod-stores=true)")
	fs.Bool("ent-auto-migrate", true, "Run Ent Schema.Create auto-migration on startup when --database-url is set and --use-ent=true")
	fs.Bool("migrate-only", false, "Run coordinated PostgreSQL Ent schema migration + append-only audit trigger and exit 0 without starting servers")
	fs.Duration("ent-slow-query-threshold", 100*time.Millisecond, "Ent slow query/mutation warning threshold")
	fs.Duration("http-server-shutdown-timeout", 25*time.Second, "Graceful shutdown drain timeout")
	fs.Duration("shutdown-readiness-delay", 0, "Delay after flipping /readyz to 503 on SIGTERM before closing HTTP/gRPC listeners")
	fs.String("database-url", "", "PostgreSQL 16 connection URL")
	fs.String("redis-addr", "", "Redis address (host:port or redis:// / rediss:// URL) for multi-pod Director Pub/Sub")
	fs.Bool("require-prod-stores", false, "Fail closed at startup if Postgres, Redis, auth secrets, metrics token, or Ent ORM are missing/disabled")
	fs.String("jwks-url", "https://auth.usedante.app/api/auth/jwks", "Better Auth JWKS endpoint")
	fs.String("jwt-issuer", "https://creators.usedante.app", "Expected JWT issuer")
	fs.String("jwt-audience", "dante-api", "Expected JWT audience")
	fs.String("auth-origin", "https://auth.usedante.app", "Better Auth origin URL for API key and session verification")
	fs.String("auth-webhook-secret", "", "HMAC-SHA256 signing secret for Better Auth lifecycle webhooks (/v1/internal/auth/events)")
	fs.String("auth-service-secret", "", "Internal service secret sent to Better Auth verification endpoints (required when --require-prod-stores=true)")
	fs.String("cors-allowed-origins", "https://creators.usedante.app", "Comma-separated exact CORS allowed origins")
	fs.String("trusted-proxy-cidrs", "", "Comma-separated trusted reverse proxy CIDRs for client IP resolution")
	fs.Bool("trust-cloudflare-ip", false, "Trust CF-Connecting-IP header when request arrives from a configured trusted proxy CIDR")
	fs.String("metrics-token", "", "Optional Bearer token required to access /metrics")
	fs.String("gemini-api-key", "", "Upstream Google Gemini API key")
	fs.String("stripe-webhook-secret", "", "Stripe webhook HMAC-SHA256 signing secret")
	fs.String("stripe-secret-key", "", "Stripe API secret key for refunds, Checkout, Billing Portal, and 1-click Cancel")
	fs.String("stripe-price-creator-pro", "", "Stripe monthly Price ID for Creator Pro subscription tier")
	fs.String("stripe-price-studio", "", "Stripe monthly Price ID for Studio subscription tier")
	fs.String("stripe-price-enterprise", "", "Stripe monthly Price ID for Enterprise subscription tier")
	fs.String("stripe-annual-price-creator-pro", "", "Stripe annual Price ID for Creator Pro subscription tier")
	fs.String("stripe-annual-price-studio", "", "Stripe annual Price ID for Studio subscription tier")
	fs.String("stripe-annual-price-enterprise", "", "Stripe annual Price ID for Enterprise subscription tier")
	fs.String("billing-return-url", billing.DefaultBillingAppOrigin+"/app/billing", "HTTPS return URL for Stripe Checkout and Billing Portal")
	fs.String("apple-environment", "Production", "Expected Apple StoreKit 2 notification environment (Production or Sandbox)")
	fs.Int64("apple-app-id", 0, "Expected Apple App Store appAppleId for StoreKit 2 notifications")
	fs.String("apple-bundle-id", "com.playbookmedia.dante", "Expected Apple bundleId for StoreKit 2 notifications")
	fs.String("resend-api-key", "", "Resend API key for 7-day annual renewal reminder emails")
	fs.String("email-from", billing.DefaultBillingEmailFrom, "Sender address for transactional billing emails")
	fs.String("r2-account-id", "", "Cloudflare R2 account ID for Editor Handoff Pack presigned URLs")
	fs.String("r2-bucket", "", "Cloudflare R2 bucket name for Editor Handoff Packs")
	fs.String("r2-access-key-id", "", "Cloudflare R2 S3-compatible access key ID")
	fs.String("r2-secret-access-key", "", "Cloudflare R2 S3-compatible secret access key")
	fs.String("r2-endpoint", "", "Optional custom S3-compatible R2 endpoint URL override")
	fs.String("pod-id", "", "Unique pod identifier for multi-pod Redis Director Hub")
	if err := fs.Parse(os.Args[1:]); err != nil {
		if errors.Is(err, pflag.ErrHelp) {
			os.Exit(0)
		}
		fmt.Fprintf(os.Stderr, "invalid command-line flags: %v\n", err)
		os.Exit(2)
	}

	viper.SetEnvPrefix("DANTE")
	viper.SetEnvKeyReplacer(strings.NewReplacer("-", "_"))
	viper.AutomaticEnv()
	if err := viper.BindPFlags(fs); err != nil {
		fmt.Fprintf(os.Stderr, "failed to bind command-line flags: %v\n", err)
		os.Exit(2)
	}

	logger, err := zap.NewProduction()
	if err != nil {
		panic(err)
	}
	defer func() { _ = logger.Sync() }()

	podID := strings.TrimSpace(viper.GetString("pod-id"))
	if podID == "" {
		if hn, err := os.Hostname(); err == nil && hn != "" {
			podID = hn
		} else {
			podID = "dante-api-" + uuid.NewString()[:8]
		}
	}

	ctx, cancelBg := context.WithCancel(context.Background())

	dbURL := strings.TrimSpace(viper.GetString("database-url"))
	redisAddr := strings.TrimSpace(viper.GetString("redis-addr"))
	authWebhookSecret := strings.TrimSpace(viper.GetString("auth-webhook-secret"))
	authServiceSecret := strings.TrimSpace(viper.GetString("auth-service-secret"))
	metricsToken := strings.TrimSpace(viper.GetString("metrics-token"))
	trustedProxyCIDRs := splitCSV(viper.GetString("trusted-proxy-cidrs"))
	trustCloudflareIP := viper.GetBool("trust-cloudflare-ip")
	requireProdStores := viper.GetBool("require-prod-stores")
	useEnt := viper.GetBool("use-ent")
	migrateOnly := viper.GetBool("migrate-only")

	if err := validateStartupConfig(startupValidationConfig{
		RequireProdStores: requireProdStores,
		MigrateOnly:       migrateOnly,
		UseEnt:            useEnt,
		DatabaseURL:       dbURL,
		RedisAddr:         redisAddr,
		AuthWebhookSecret: authWebhookSecret,
		AuthServiceSecret: authServiceSecret,
		MetricsToken:      metricsToken,
		TrustCloudflareIP: trustCloudflareIP,
		TrustedProxyCIDRs: trustedProxyCIDRs,
	}); err != nil {
		logger.Fatal("Invalid startup configuration", zap.Error(err))
	}

	if migrateOnly {
		pgCfg, err := pgxpool.ParseConfig(dbURL)
		if err != nil {
			logger.Fatal("Invalid PostgreSQL --database-url for --migrate-only", zap.Error(err))
		}
		pgCfg.MaxConns = 4
		pgCfg.MinConns = 1
		pgCfg.MaxConnLifetime = 5 * time.Minute

		pool, err := pgxpool.NewWithConfig(ctx, pgCfg)
		if err != nil {
			logger.Fatal("Failed to connect to PostgreSQL for --migrate-only", zap.Error(err))
		}
		defer pool.Close()

		pingCtx, pingCancel := context.WithTimeout(ctx, 10*time.Second)
		pingErr := pool.Ping(pingCtx)
		pingCancel()
		if pingErr != nil {
			logger.Fatal("Failed to ping PostgreSQL for --migrate-only", zap.Error(pingErr))
		}

		sqlDB := stdlib.OpenDBFromPool(pool)
		migClient, err := entmw.OpenPostgresDB(ctx, sqlDB)
		if err != nil {
			_ = sqlDB.Close()
			logger.Fatal("Failed to initialize Ent PostgreSQL client for --migrate-only", zap.Error(err))
		}
		defer func() { _ = migClient.Close() }()

		if err := runCoordinatedEntAutoMigrate(ctx, pool, logger, func(migCtx context.Context) error {
			return migClient.Schema.Create(migCtx)
		}); err != nil {
			logger.Fatal("PostgreSQL Ent schema migration failed", zap.Error(err))
		}
		logger.Info("PostgreSQL Ent schema migration and append-only audit trigger completed successfully",
			zap.String("version", version.VERSION))
		cancelBg()
		return
	}

	promReg := prometheus.NewRegistry()

	// Initialize Ent ORM + full 19-middleware stack (hooks + query interceptors) over
	// PostgreSQL 16 when --database-url is set, or pure-Go SQLite in-memory for local dev.
	var pgPool *pgxpool.Pool
	var entClient *ent.Client
	var installedEntMW []string
	var orgStore org.Store = org.NewMemoryStore()
	var billingStore billing.Store = billing.NewMemoryStore()
	var syncStore dantesync.Store = dantesync.NewMemoryStore()
	var reviewStore reviews.Store = reviews.NewMemoryStore()
	var handoffStore handoff.Store = handoff.NewMemoryStore()
	var quotaStore aiproxy.QuotaStore = aiproxy.NewMemoryQuotaStore()

	if dbURL != "" {
		pgCfg, err := pgxpool.ParseConfig(dbURL)
		if err != nil {
			logger.Fatal("Invalid PostgreSQL --database-url", zap.Error(err))
		}
		pgCfg.MaxConns = 25
		pgCfg.MinConns = 2
		pgCfg.MaxConnLifetime = 30 * time.Minute

		pool, err := pgxpool.NewWithConfig(ctx, pgCfg)
		if err != nil {
			logger.Fatal("Failed to connect to PostgreSQL", zap.Error(err))
		}
		pingCtx, pingCancel := context.WithTimeout(ctx, 5*time.Second)
		pingErr := pool.Ping(pingCtx)
		pingCancel()
		if pingErr != nil {
			pool.Close()
			logger.Fatal("Failed to ping PostgreSQL on startup", zap.Error(pingErr))
		}
		pgPool = pool
		defer pool.Close()

		// Share a single *sql.DB adapter across PostgresQuotaStore and Ent so we never
		// allocate duplicate stdlib pools or double-close handles.
		sqlDB := stdlib.OpenDBFromPool(pool)
		quotaStore = aiproxy.NewPostgresQuotaStoreFromStdDB(sqlDB)

		if useEnt {
			entClient, err = entmw.OpenPostgresDB(ctx, sqlDB)
			if err != nil {
				_ = sqlDB.Close()
				logger.Fatal("Failed to initialize Ent PostgreSQL client", zap.Error(err))
			}
			// entClient.Close() closes the underlying sqlDB.
			defer func() { _ = entClient.Close() }()
			if viper.GetBool("ent-auto-migrate") {
				if err := runCoordinatedEntAutoMigrate(ctx, pgPool, logger, func(migCtx context.Context) error {
					return entClient.Schema.Create(migCtx)
				}); err != nil {
					logger.Fatal("Failed to run Ent PostgreSQL schema auto-migration", zap.Error(err))
				}
			}
			installedEntMW = entmw.InstallAll(entClient, entmw.Config{
				Logger:             logger,
				SlowQueryThreshold: viper.GetDuration("ent-slow-query-threshold"),
				MetricsRegistry:    promReg,
			})
			orgStore = entmw.NewEntOrgStore(entClient)
			billingStore = entmw.NewEntBillingStore(entClient)
			syncStore = entmw.NewEntSyncStore(entClient)
			reviewStore = entmw.NewEntReviewStore(entClient)
			handoffStore = entmw.NewEntHandoffStore(entClient)
			logger.Info("Initialized Ent PostgreSQL ORM + middleware stack (all 5 domain stores)",
				zap.Int("ent_middlewares", len(installedEntMW)),
				zap.Bool("ent_auto_migrate", viper.GetBool("ent-auto-migrate")))
		} else {
			defer func() { _ = sqlDB.Close() }()
			orgStore = org.NewPostgresStore(pool)
			logger.Info("Connected PostgreSQL stores (org + ai_usage_ledger)")
		}
	} else if useEnt {
		entClient, err = entmw.OpenSQLiteMemory(ctx)
		if err != nil {
			logger.Fatal("Failed to initialize Ent SQLite memory client", zap.Error(err))
		}
		defer func() { _ = entClient.Close() }()
		installedEntMW = entmw.InstallAll(entClient, entmw.Config{
			Logger:             logger,
			SlowQueryThreshold: viper.GetDuration("ent-slow-query-threshold"),
			MetricsRegistry:    promReg,
		})
		orgStore = entmw.NewEntOrgStore(entClient)
		billingStore = entmw.NewEntBillingStore(entClient)
		syncStore = entmw.NewEntSyncStore(entClient)
		reviewStore = entmw.NewEntReviewStore(entClient)
		handoffStore = entmw.NewEntHandoffStore(entClient)
		logger.Info("Initialized Ent SQLite in-memory ORM + middleware stack (all 5 domain stores)",
			zap.Int("ent_middlewares", len(installedEntMW)))
	}

	// Optional Redis 7 client for multi-pod Director WebSocket Pub/Sub & token revocation.
	var redisClient redis.UniversalClient
	if redisAddr != "" {
		redisOpts, redisErr := parseRedisOptions(redisAddr)
		if redisErr != nil {
			logger.Fatal("Invalid --redis-addr configuration", zap.Error(redisErr))
		}
		redisClient = redis.NewClient(redisOpts)
		defer func() { _ = redisClient.Close() }()
		rPingCtx, rPingCancel := context.WithTimeout(ctx, 5*time.Second)
		rPingErr := redisClient.Ping(rPingCtx).Err()
		rPingCancel()
		if rPingErr != nil {
			if requireProdStores {
				logger.Fatal("Failed to ping Redis on startup", zap.Error(rPingErr))
			}
			logger.Warn("Redis startup ping failed; continuing in non-prod mode", zap.Error(rPingErr))
		}
		logger.Info("Configured Redis client for multi-pod Director Hub", zap.String("addr", redisOpts.Addr), zap.Bool("tls", redisOpts.TLSConfig != nil))
	}

	var bgWG sync.WaitGroup
	// Registered AFTER DB/Redis defers so LIFO shutdown ALWAYS stops & drains background
	// workers before closing PostgreSQL or Redis connection pools.
	defer func() {
		cancelBg()
		bgWG.Wait()
	}()

	jwksVerifier, err := auth.NewJWKSVerifier(auth.JWKSConfig{
		JWKSURL:  viper.GetString("jwks-url"),
		Issuer:   viper.GetString("jwt-issuer"),
		Audience: viper.GetString("jwt-audience"),
	})
	if err != nil {
		logger.Fatal("Invalid JWKS verifier config", zap.Error(err))
	}

	var revocationStore auth.RevocationStore = auth.NewMemoryRevocationStore()
	if redisClient != nil {
		revocationStore = auth.NewRedisRevocationStore(redisClient)
	}

	var betterAuthClient *auth.BetterAuthClient
	if authOrigin := strings.TrimSpace(viper.GetString("auth-origin")); authOrigin != "" {
		betterAuthClient, err = auth.NewBetterAuthClient(auth.BetterAuthConfig{
			AuthOrigin:            authOrigin,
			InternalServiceSecret: viper.GetString("auth-service-secret"),
		})
		if err != nil {
			logger.Fatal("Invalid Better Auth client config", zap.Error(err))
		}
	}

	orgSvc := org.NewService(orgStore)

	verifier := auth.NewCompositeAuthenticator(auth.CompositeAuthenticatorConfig{
		JWKS:                     jwksVerifier,
		BetterAuth:               betterAuthClient,
		Revocation:               revocationStore,
		AllowOpaqueSessionTokens: betterAuthClient != nil,
		LivePolicyResolver: func(ctx context.Context, p auth.Principal) (auth.PolicySnapshot, error) {
			membership, active, err := orgSvc.ResolveLivePolicy(ctx, p.OrgID, p.UserID)
			if err != nil {
				return auth.PolicySnapshot{}, err
			}
			if !active {
				return auth.PolicySnapshot{ActiveMember: false}, nil
			}
			var allowedWorkspaces []string
			if membership.DefaultWorkspaceID != "" {
				allowedWorkspaces = append(allowedWorkspaces, membership.DefaultWorkspaceID)
			}
			if reqWS := strings.TrimSpace(p.WorkspaceID); reqWS != "" && reqWS != membership.DefaultWorkspaceID {
				belongs, wsErr := orgSvc.WorkspaceBelongsToOrg(ctx, membership.Organization.ID, reqWS)
				if wsErr != nil {
					return auth.PolicySnapshot{}, wsErr
				}
				if belongs {
					allowedWorkspaces = append(allowedWorkspaces, reqWS)
				}
			}
			return auth.PolicySnapshot{
				OrgID:               membership.Organization.ID,
				DefaultWorkspaceID:  membership.DefaultWorkspaceID,
				AllowedWorkspaces:   allowedWorkspaces,
				Role:                membership.Role,
				PlanTier:            membership.Organization.PlanTier,
				EnforceLocalOnlyNDA: membership.Organization.EnforceLocalOnlyMedia,
				AllowHostedAI:       membership.Organization.AllowHostedAI,
				SSOEnforced:         membership.Organization.SSOEnforced,
				RequireMFA:          membership.Organization.RequireMFA,
				ActiveMember:        true,
			}, nil
		},
	})

	authWebhookHandler := auth.NewLifecycleWebhookHandler(auth.LifecycleWebhookConfig{
		WebhookSecret:  viper.GetString("auth-webhook-secret"),
		Revocation:     revocationStore,
		BetterAuth:     betterAuthClient,
		Redis:          redisClient,
		OrgSyncHandler: buildOrgSyncHandler(orgSvc),
	})

	var stripeRefunder billing.StripeRefunder
	var checkoutCreator billing.CheckoutCreator
	var portalCreator billing.PortalCreator
	var subscriptionCanceler billing.SubscriptionCanceler
	if stripeSecretKey := strings.TrimSpace(viper.GetString("stripe-secret-key")); stripeSecretKey != "" {
		stripeClient, stripeErr := billing.NewStripeHTTPClient(billing.StripeHTTPClientConfig{
			SecretKey: stripeSecretKey,
			PriceIDs: map[billing.PlanTier]string{
				billing.TierCreatorPro: strings.TrimSpace(viper.GetString("stripe-price-creator-pro")),
				billing.TierStudio:     strings.TrimSpace(viper.GetString("stripe-price-studio")),
				billing.TierEnterprise: strings.TrimSpace(viper.GetString("stripe-price-enterprise")),
			},
			AnnualPriceIDs: map[billing.PlanTier]string{
				billing.TierCreatorPro: strings.TrimSpace(viper.GetString("stripe-annual-price-creator-pro")),
				billing.TierStudio:     strings.TrimSpace(viper.GetString("stripe-annual-price-studio")),
				billing.TierEnterprise: strings.TrimSpace(viper.GetString("stripe-annual-price-enterprise")),
			},
		})
		if stripeErr != nil {
			logger.Fatal("Invalid Stripe HTTP client configuration", zap.Error(stripeErr))
		}
		stripeRefunder = stripeClient
		checkoutCreator = stripeClient
		portalCreator = stripeClient
		subscriptionCanceler = stripeClient
		logger.Info("Configured Stripe HTTP client (refunds, checkout, portal, cancel)")
	}

	billingReturnURL := strings.TrimSpace(viper.GetString("billing-return-url"))
	var renewalNotifier billing.Notifier
	if resendKey := strings.TrimSpace(viper.GetString("resend-api-key")); resendKey != "" {
		notifier, notifErr := billing.NewResendRenewalNotifier(billing.ResendRenewalNotifierConfig{
			APIKey:    resendKey,
			From:      strings.TrimSpace(viper.GetString("email-from")),
			AppOrigin: deriveAppOrigin(billingReturnURL),
		})
		if notifErr != nil {
			logger.Fatal("Invalid Resend renewal notifier configuration", zap.Error(notifErr))
		}
		renewalNotifier = notifier
		logger.Info("Configured Resend 7-day annual renewal email notifier")
	}

	appleVerifier, appleErr := billing.NewAppleStoreKitVerifier(
		strings.TrimSpace(viper.GetString("apple-environment")),
		viper.GetInt64("apple-app-id"),
		strings.TrimSpace(viper.GetString("apple-bundle-id")),
		nil,
	)
	if appleErr != nil {
		logger.Fatal("Invalid Apple StoreKit 2 verifier configuration", zap.Error(appleErr))
	}

	billingSvc := billing.NewService(billing.ServiceConfig{
		Store:                billingStore,
		StripeWebhookSecret:  strings.TrimSpace(viper.GetString("stripe-webhook-secret")),
		AppleVerifier:        appleVerifier,
		Refunder:             stripeRefunder,
		CheckoutCreator:      checkoutCreator,
		PortalCreator:        portalCreator,
		SubscriptionCanceler: subscriptionCanceler,
		Notifier:             renewalNotifier,
		ReturnURL:            billingReturnURL,
		OnPlanChange: func(ctx context.Context, orgID, tier string, seats int) error {
			_, err := orgSvc.ApplyBillingPlan(ctx, orgID, tier, seats)
			return err
		},
	})

	handoffR2Cfg := handoff.R2Config{
		AccountID:       strings.TrimSpace(viper.GetString("r2-account-id")),
		Bucket:          strings.TrimSpace(viper.GetString("r2-bucket")),
		AccessKeyID:     strings.TrimSpace(viper.GetString("r2-access-key-id")),
		SecretAccessKey: strings.TrimSpace(viper.GetString("r2-secret-access-key")),
		Endpoint:        strings.TrimSpace(viper.GetString("r2-endpoint")),
	}
	aiHandler := aiproxy.NewHandler(aiproxy.Config{
		GeminiAPIKey: viper.GetString("gemini-api-key"),
		QuotaStore:   quotaStore,
		ExtractPrincipalWithErr: func(r *http.Request) (aiproxy.PrincipalInfo, error) {
			if p, ok := auth.PrincipalFromContext(r.Context()); ok {
				return aiproxy.PrincipalInfo{
					UserID:        p.UserID,
					OrgID:         p.OrgID,
					Tier:          aiproxy.PlanTier(p.PlanTier),
					AllowHostedAI: p.AllowHostedAI,
				}, nil
			}
			tok, ok := auth.ExtractCredential(r)
			if !ok {
				return aiproxy.PrincipalInfo{}, auth.ErrMalformedToken
			}
			p, err := verifier.VerifyToken(r.Context(), tok)
			if err != nil {
				if errors.Is(err, auth.ErrMFARequired) ||
					errors.Is(err, auth.ErrSSORequired) ||
					errors.Is(err, auth.ErrMembershipRevoked) ||
					errors.Is(err, auth.ErrCrossTenantWorkspace) ||
					errors.Is(err, auth.ErrInsufficientScope) {
					return aiproxy.PrincipalInfo{}, fmt.Errorf("%w: %w", aiproxy.ErrForbidden, err)
				}
				return aiproxy.PrincipalInfo{}, err
			}
			return aiproxy.PrincipalInfo{
				UserID:        p.UserID,
				OrgID:         p.OrgID,
				Tier:          aiproxy.PlanTier(p.PlanTier),
				AllowHostedAI: p.AllowHostedAI,
			}, nil
		},
	})

	// Background SRE workers: 5-min stale pending quota reaper & hourly 7-day annual renewal sweep.
	// Tracked with bgWG so graceful shutdown always drains workers BEFORE DB/Redis pools close.
	bgWG.Add(1)
	go func() {
		defer bgWG.Done()
		aiproxy.RunStalePendingReaper(ctx, quotaStore, time.Minute, 5*time.Minute, func(err error) {
			logger.Warn("stale pending AI quota reaper error", zap.Error(err))
		})
	}()
	bgWG.Add(1)
	go func() {
		defer bgWG.Done()
		ticker := time.NewTicker(1 * time.Hour)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				runCoordinatedRenewalSweep(ctx, pgPool, redisClient, podID, billingSvc, logger)
			}
		}
	}()

	var dirHub *director.Hub
	if redisClient != nil {
		dirHub = director.NewHub(redisClient, podID)
	}

	corsOrigins := splitCSV(viper.GetString("cors-allowed-origins"))
	if _, err := dantehttp.NewTrustedProxyResolver(trustedProxyCIDRs); err != nil {
		logger.Fatal("Invalid --trusted-proxy-cidrs configuration", zap.Error(err))
	}

	srv := dantehttp.NewServer(dantehttp.Config{
		Host:                 viper.GetString("host"),
		Port:                 viper.GetString("port"),
		Verifier:             verifier,
		AuthWebhookHandler:   authWebhookHandler,
		OrgService:            orgSvc,
		BillingService:        billingSvc,
		AIProxyHandler:        aiHandler,
		SyncStore:             syncStore,
		ReviewStore:           reviewStore,
		HandoffStore:          handoffStore,
		HandoffR2Config:       handoffR2Cfg,
		DirectorHub:           dirHub,
		EntMiddlewares:       installedEntMW,
		CORSAllowedOrigins:    corsOrigins,
		TrustedProxyCIDRs:     trustedProxyCIDRs,
		TrustCloudflareHeader: trustCloudflareIP,
		MetricsToken:          metricsToken,
		PrometheusRegisterer: promReg,
		PrometheusGatherer:   promReg,
	}, logger)

	var drainables []signals.Drainable
	if dirHub != nil {
		drainables = append(drainables, dirHub)
	}

	// Start restored & extended podinfo gRPC server (grpc.health.v1 + reflection + Dante StudioService)
	if grpcPort := strings.TrimSpace(viper.GetString("grpc-port")); grpcPort != "" && grpcPort != "0" {
		grpcSrv := dantegrpc.NewServer(dantegrpc.Config{
			Host:            viper.GetString("host"),
			Port:            grpcPort,
			PodID:           podID,
			Verifier:        verifier,
			OrgService:      orgSvc,
			QuotaStore:      quotaStore,
			ReviewStore:     reviewStore,
			EntMiddlewares:  installedEntMW,
			MetricsRegistry: promReg,
		}, logger)
		if err := grpcSrv.ListenAndServe(); err != nil {
			logger.Fatal("Failed to start gRPC server", zap.Error(err))
		}
		drainables = append(drainables, grpcSrv)
	}

	logger.Info("dante-api initialized",
		zap.String("version", version.VERSION),
		zap.String("pod_id", podID),
		zap.Int("ent_middlewares", len(installedEntMW)),
	)
	httpServer := srv.ListenAndServe()

	stopCh := signals.SetupSignalHandler()
	healthy, ready := srv.HealthStatePointers()
	sd := signals.NewShutdownWithReadinessDelay(
		viper.GetDuration("http-server-shutdown-timeout"),
		viper.GetDuration("shutdown-readiness-delay"),
		logger,
	)
	sd.Graceful(stopCh, httpServer, healthy, ready, drainables...)
	cancelBg()
	bgWG.Wait()
}

type startupValidationConfig struct {
	RequireProdStores bool
	MigrateOnly       bool
	UseEnt            bool
	DatabaseURL       string
	RedisAddr         string
	AuthWebhookSecret string
	AuthServiceSecret string
	MetricsToken      string
	TrustCloudflareIP bool
	TrustedProxyCIDRs []string
}

func validateStartupConfig(cfg startupValidationConfig) error {
	if cfg.MigrateOnly {
		if strings.TrimSpace(cfg.DatabaseURL) == "" {
			return errors.New("--migrate-only=true requires non-empty --database-url (DANTE_DATABASE_URL)")
		}
		return nil
	}
	if cfg.TrustCloudflareIP && len(cfg.TrustedProxyCIDRs) == 0 {
		return errors.New("--trust-cloudflare-ip=true requires non-empty --trusted-proxy-cidrs")
	}
	if cfg.RequireProdStores {
		if !cfg.UseEnt {
			return errors.New("--require-prod-stores is enabled; --use-ent=true is required in production")
		}
		var missing []string
		if strings.TrimSpace(cfg.DatabaseURL) == "" {
			missing = append(missing, "--database-url (DANTE_DATABASE_URL)")
		}
		if strings.TrimSpace(cfg.RedisAddr) == "" {
			missing = append(missing, "--redis-addr (DANTE_REDIS_ADDR)")
		}
		if strings.TrimSpace(cfg.AuthWebhookSecret) == "" {
			missing = append(missing, "--auth-webhook-secret (DANTE_AUTH_WEBHOOK_SECRET)")
		}
		if strings.TrimSpace(cfg.AuthServiceSecret) == "" {
			missing = append(missing, "--auth-service-secret (DANTE_AUTH_SERVICE_SECRET)")
		}
		if strings.TrimSpace(cfg.MetricsToken) == "" {
			missing = append(missing, "--metrics-token (DANTE_METRICS_TOKEN)")
		}
		if len(missing) > 0 {
			return fmt.Errorf("--require-prod-stores is enabled; missing required configuration: %s", strings.Join(missing, ", "))
		}
	}
	return nil
}

func parseRedisOptions(raw string) (*redis.Options, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil, errors.New("empty redis address")
	}
	lower := strings.ToLower(trimmed)
	if strings.HasPrefix(lower, "redis://") || strings.HasPrefix(lower, "rediss://") {
		opts, err := redis.ParseURL(trimmed)
		if err != nil {
			return nil, fmt.Errorf("parse redis URL: %w", err)
		}
		if strings.HasPrefix(lower, "rediss://") {
			if opts.TLSConfig == nil {
				opts.TLSConfig = &tls.Config{MinVersion: tls.VersionTLS12}
			} else if opts.TLSConfig.MinVersion < tls.VersionTLS12 {
				opts.TLSConfig.MinVersion = tls.VersionTLS12
			}
		}
		return opts, nil
	}
	return &redis.Options{Addr: trimmed}, nil
}

func deriveAppOrigin(billingReturnURL string) string {
	trimmed := strings.TrimSpace(billingReturnURL)
	if trimmed == "" {
		return billing.DefaultBillingAppOrigin
	}
	u, err := url.Parse(trimmed)
	if err != nil || !strings.EqualFold(u.Scheme, "https") || strings.TrimSpace(u.Host) == "" {
		return billing.DefaultBillingAppOrigin
	}
	return "https://" + u.Host
}

const (
	renewalSweepLockKey = "dante:billing:renewal_sweep"
	entMigrateLockKey   = "dante:ent:migrate"
	entMigrateTimeout   = 60 * time.Second
)

const (
	sqlCreateAuditAppendOnlyFunc = `CREATE OR REPLACE FUNCTION prevent_org_audit_event_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'org_audit_events is append-only; % is not permitted', TG_OP;
END;
$$`
	sqlDropAuditAppendOnlyTrigger   = `DROP TRIGGER IF EXISTS trg_org_audit_events_append_only ON org_audit_events`
	sqlCreateAuditAppendOnlyTrigger = `CREATE TRIGGER trg_org_audit_events_append_only
BEFORE UPDATE OR DELETE ON org_audit_events
FOR EACH ROW
EXECUTE FUNCTION prevent_org_audit_event_mutation()`
)

// runCoordinatedEntAutoMigrate serializes startup/job Ent DDL schema creation across pods
// using a dedicated-connection Postgres session advisory lock with a 60s timeout, and
// idempotently installs the append-only trigger trg_org_audit_events_append_only on
// org_audit_events. If pg_advisory_unlock fails, the underlying connection is explicitly
// closed before Release() so a session still holding the advisory lock never returns to pgPool.
func runCoordinatedEntAutoMigrate(
	ctx context.Context,
	pgPool *pgxpool.Pool,
	logger *zap.Logger,
	migrateFn func(context.Context) error,
) error {
	if migrateFn == nil {
		return nil
	}
	migCtx, cancel := context.WithTimeout(ctx, entMigrateTimeout)
	defer cancel()

	var lockConn *pgxpool.Conn
	if pgPool != nil {
		conn, err := pgPool.Acquire(migCtx)
		if err != nil {
			return fmt.Errorf("acquire postgres connection for ent migration lock: %w", err)
		}
		defer conn.Release()

		if _, err := conn.Exec(migCtx, "SELECT pg_advisory_lock(hashtext($1))", entMigrateLockKey); err != nil {
			return fmt.Errorf("acquire ent migration advisory lock: %w", err)
		}
		defer func() {
			unlockCtx, unlockCancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer unlockCancel()
			if _, unlockErr := conn.Exec(unlockCtx, "SELECT pg_advisory_unlock(hashtext($1))", entMigrateLockKey); unlockErr != nil {
				if logger != nil {
					logger.Warn("ent migration advisory unlock failed; closing pooled connection", zap.Error(unlockErr))
				}
				_ = conn.Conn().Close(unlockCtx)
			}
		}()
		lockConn = conn
	}

	if err := migrateFn(migCtx); err != nil {
		return err
	}

	if lockConn != nil {
		for _, stmt := range []string{
			sqlCreateAuditAppendOnlyFunc,
			sqlDropAuditAppendOnlyTrigger,
			sqlCreateAuditAppendOnlyTrigger,
		} {
			if _, err := lockConn.Exec(migCtx, stmt); err != nil {
				return fmt.Errorf("install org_audit_events append-only trigger: %w", err)
			}
		}
	}

	return nil
}

// runCoordinatedRenewalSweep coordinates hourly 7-day renewal email sweeps across pods
// using Postgres pg_try_advisory_lock (preferred) or a Redis SET NX EX lease so only one
// pod executes each hourly sweep.
func runCoordinatedRenewalSweep(
	ctx context.Context,
	pgPool *pgxpool.Pool,
	redisClient redis.UniversalClient,
	podID string,
	billingSvc *billing.Service,
	logger *zap.Logger,
) {
	if pgPool != nil {
		conn, err := pgPool.Acquire(ctx)
		if err != nil {
			logger.Warn("annual renewal sweep failed to acquire postgres connection", zap.Error(err))
			return
		}
		defer conn.Release()

		var acquired bool
		if err := conn.QueryRow(ctx, "SELECT pg_try_advisory_lock(hashtext($1))", renewalSweepLockKey).Scan(&acquired); err != nil {
			logger.Warn("annual renewal sweep advisory lock error", zap.Error(err))
			return
		}
		if !acquired {
			return
		}
		defer func() {
			unlockCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			if _, unlockErr := conn.Exec(unlockCtx, "SELECT pg_advisory_unlock(hashtext($1))", renewalSweepLockKey); unlockErr != nil {
				logger.Warn("annual renewal sweep advisory unlock failed; closing pooled connection", zap.Error(unlockErr))
				_ = conn.Conn().Close(unlockCtx)
			}
		}()
	} else if redisClient != nil {
		acquired, err := redisClient.SetNX(ctx, renewalSweepLockKey+":lease", podID, 50*time.Minute).Result()
		if err != nil {
			logger.Warn("annual renewal sweep redis lease error", zap.Error(err))
			return
		}
		if !acquired {
			return
		}
	}

	if _, sweepErr := billingSvc.SweepUpcomingRenewals(ctx, time.Now().UTC()); sweepErr != nil && !errors.Is(sweepErr, billing.ErrNotifierNotConfigured) {
		logger.Warn("annual renewal notice sweep error", zap.Error(sweepErr))
	}
}

func splitCSV(raw string) []string {
	if strings.TrimSpace(raw) == "" {
		return nil
	}
	parts := strings.Split(raw, ",")
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		if trimmed := strings.TrimSpace(p); trimmed != "" {
			out = append(out, trimmed)
		}
	}
	return out
}

func buildOrgSyncHandler(orgSvc *org.Service) func(ctx context.Context, ev auth.LifecycleEvent) error {
	return func(ctx context.Context, ev auth.LifecycleEvent) error {
		switch ev.Type {
		case "organization.created":
			return orgSvc.SyncExternalOrg(ctx, ev.OrgID, ev.OrgSlug, ev.OrgName, ev.UserID, ev.Email, ev.DisplayName)
		case "member.added":
			return orgSvc.SyncExternalMember(ctx, ev.OrgID, ev.UserID, ev.Email, ev.DisplayName, auth.Role(strings.ToLower(strings.TrimSpace(ev.Role))))
		case "member.role_updated":
			return orgSvc.SyncExternalMemberRole(ctx, ev.OrgID, ev.UserID, auth.Role(strings.ToLower(strings.TrimSpace(ev.Role))))
		case "member.removed":
			return orgSvc.SyncExternalMemberRemoved(ctx, ev.OrgID, ev.UserID)
		default:
			return nil
		}
	}
}
